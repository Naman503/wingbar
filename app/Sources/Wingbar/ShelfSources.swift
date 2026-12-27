import AppKit
import WingbarCore

/// Keeps the text copied lately. macOS has no notice for a new copy, so this
/// compares one number a second and reads only when it changed. It's kept for a
/// week, also over a restart (`TextVault`).
@MainActor
final class ClipboardWatcher {
    private(set) var texts = CopiedTexts()
    /// macOS asks each time, or refuses: then nothing is read.
    private(set) var isRefused = false
    var onChange: () -> Void = {}
    private let board: NSPasteboard
    private var seen = 0
    private var timer: Timer?
    private let vault: TextVault?
    /// What was saved is back in the list; until then nothing is written over it.
    private var isRestored = false
    private var restoring: Task<Void, Never>?
    /// Taken off the list before the saved ones were back in it: those must not return.
    private var forgotten: Set<String> = [], isAllForgotten = false
    private var saving: Task<Void, Never>?
    private var quitting: NSObjectProtocol?

    init(board: NSPasteboard, vault: TextVault?) {
        self.board = board
        self.vault = vault
    }

    func start() {
        guard timer == nil else { return }
        seen = board.changeCount
        restore()
        lookSoon()
    }

    /// Someone at the Mac copies things; with no key or click for a minute, a look now and then will do.
    private func lookSoon() {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let wait: TimeInterval = idle > 60 ? 3 : 1
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.timer != nil else { return }
                self.look()
                self.lookSoon()
            }
        }
        // Lets macOS wake for this together with other things.
        timer.tolerance = wait * 0.4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Turned off: nothing copied stays behind.
    func stop() {
        timer?.invalidate()
        timer = nil
        saving?.cancel()
        // What it's still reading is about to be deleted.
        restoring?.cancel()
        isRestored = false
        forgotten = []
        isAllForgotten = false
        if let quitting { NotificationCenter.default.removeObserver(quitting) }
        quitting = nil
        texts.removeAll()
        vault?.clear()
    }

    private func restore() {
        guard let vault else { return }
        quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRestored else { return }
                vault.save(self.texts.items, andWait: true)
            }
        }
        restoring = Task { [weak self] in
            let saved = await vault.load()
            guard !Task.isCancelled, let saved, let self else { return }
            self.texts.restore(self.isAllForgotten ? [] : saved.filter { !self.forgotten.contains($0.text) }, now: Date())
            self.forgotten = []
            self.isRestored = true
            if self.texts.items != saved { vault.save(self.texts.items) }
            self.onChange()
        }
    }

    /// Several copies in a row are written once.
    private func saveSoon() {
        guard let vault, isRestored else { return }
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            vault.save(self.texts.items)
        }
    }

    /// Before the list shows. (Copying something does it too.)
    func dropOld() {
        if texts.trim(now: Date()) { saveSoon() }
    }

    func look() {
        let count = board.changeCount
        guard count != seen else { return }
        seen = count
        if #available(macOS 15.4, *) { isRefused = [.ask, .alwaysDeny].contains(board.accessBehavior) }
        let types = board.types ?? []
        guard !isRefused, types.contains(.string), !types.contains(.fileURL), !CopiedTexts.isPrivate(types: types.map(\.rawValue)),
              let text = board.string(forType: .string), texts.add(text, at: Date()) else { return }
        saveSoon()
        onChange()
    }

    func forget(_ text: String?) {
        if let text { texts.remove(text) } else { texts.removeAll() }
        // What the user takes off the list is gone from the disk at once.
        if isRestored {
            saving?.cancel()
            vault?.save(texts.items)
        } else if let text {
            forgotten.insert(text)
        } else {
            isAllForgotten = true
            // Needs no key, so it works without the Keychain too.
            vault?.clear()
        }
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
