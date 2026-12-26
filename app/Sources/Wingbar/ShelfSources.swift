import AppKit
import WingbarCore

/// Keeps the text copied lately. macOS has no notice for a new copy, so this
/// compares one number a second and reads only when it changed.
@MainActor
final class ClipboardWatcher {
    private(set) var texts = CopiedTexts()
    /// macOS asks each time, or refuses: then nothing is read.
    private(set) var isRefused = false
    var onChange: () -> Void = {}
    private let board: NSPasteboard
    private var seen = 0
    private var timer: Timer?

    init(board: NSPasteboard) { self.board = board }

    func start() {
        guard timer == nil else { return }
        seen = board.changeCount
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        // Lets macOS wake for this together with other things.
        timer.tolerance = 0.4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        texts.removeAll()
    }

    func look() {
        let count = board.changeCount
        guard count != seen else { return }
        seen = count
        if #available(macOS 15.4, *) { isRefused = [.ask, .alwaysDeny].contains(board.accessBehavior) }
        let types = board.types ?? []
        guard !isRefused, types.contains(.string), !types.contains(.fileURL), !CopiedTexts.isPrivate(types: types.map(\.rawValue)),
              let text = board.string(forType: .string), texts.add(text, at: Date()) else { return }
        onChange()
    }

    func forget(_ text: String?) {
        if let text { texts.remove(text) } else { texts.removeAll() }
        onChange()
    }
}

struct ParkedFile: Equatable {
    var url: URL
    /// Wingbar's own copy of something that was no file yet (a picture from a web page).
    var isOwn: Bool { url.deletingLastPathComponent().standardizedFileURL == ParkedFiles.ownFolder.standardizedFileURL }
}

/// Files dropped on the notch to pick up later. They stay where they are;
/// this remembers which, also when they are renamed or moved.
@MainActor
final class ParkedFiles {
    private(set) var files: [ParkedFile] = []
    var onChange: () -> Void = {}
    private let key: String?
    nonisolated static let ownFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Wingbar/Parked", isDirectory: true)

    /// `key`: where in the defaults they are kept; nil keeps nothing (the self-check).
    init(key: String?) { self.key = key }

    /// Leaves out files that are gone and follows those that moved.
    func refresh() {
        guard let key else { return }
        let bookmarks = UserDefaults.standard.array(forKey: key) as? [Data] ?? []
        files = bookmarks.compactMap { data in
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale),
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return ParkedFile(url: url)
        }
    }

    func add(_ urls: [URL]) {
        let new = urls.map { ParkedFile(url: $0.standardizedFileURL) }
        files = new + files.filter { !new.contains($0) }
        save()
    }

    func remove(_ gone: [ParkedFile]) {
        files.removeAll { gone.contains($0) }
        let own = gone.filter(\.isOwn).map(\.url)
        if !own.isEmpty { NSWorkspace.shared.recycle(own) { _, _ in } }
        save()
    }

    private func save() {
        if let key { UserDefaults.standard.set(files.compactMap { try? $0.url.bookmarkData() }, forKey: key) }
        onChange()
    }

    /// Takes whatever was dropped: files, files an app has yet to write, or a bare picture.
    func take(_ board: NSPasteboard) {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { return add(urls) }
        try? FileManager.default.createDirectory(at: Self.ownFolder, withIntermediateDirectories: true)
        if let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !promises.isEmpty {
            for promise in promises {
                promise.receivePromisedFiles(atDestination: Self.ownFolder, operationQueue: .init()) { url, error in
                    guard error == nil else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.add([url]) } }
                }
            }
        } else if let data = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
            let url = Self.ownFolder.appendingPathComponent("Picture \(Int(Date().timeIntervalSince1970)).png")
            if (try? data.write(to: url, options: .atomic)) != nil { add([url]) }
        }
    }
}
