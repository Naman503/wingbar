import AppKit
import WingbarCore

/// macOS's own screenshot settings (what Screenshot.app › Options changes).
enum SystemScreenshots {
    private static let domain = "com.apple.screencapture" as CFString
    private static let thumbnailBefore = "screenshotThumbnailBefore"
    private static let targetBefore = "screenshotTargetBefore"

    static var folder: URL {
        CFPreferencesAppSynchronize(domain)
        return ScreenshotFolder.location(setting: CFPreferencesCopyAppValue("location" as CFString, domain) as? String,
                                         home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// The corner preview holds back the file until it goes away, and dragging it
    /// off saves nothing at all. Without it, macOS writes the file right away.
    /// What was set before is remembered and put back when this is turned off.
    static func setSavesAtOnce(_ on: Bool) {
        let own = UserDefaults.standard
        CFPreferencesAppSynchronize(domain)
        if on {
            if own.object(forKey: thumbnailBefore) == nil {
                own.set((read("show-thumbnail") as? Bool) ?? true, forKey: thumbnailBefore)
                own.set((read("target") as? String) ?? "", forKey: targetBefore)
            }
            if read("show-thumbnail") as? Bool != false { write("show-thumbnail", false as CFBoolean) }
            // "Clipboard", "Preview", "Mail"… would keep no file.
            if let target = read("target") as? String, target != "file" { write("target", "file" as CFString) }
        } else if let thumbnail = own.object(forKey: thumbnailBefore) as? Bool {
            write("show-thumbnail", thumbnail ? nil : false as CFBoolean)
            if let target = own.string(forKey: targetBefore) { write("target", target.isEmpty ? nil : target as CFString) }
            own.removeObject(forKey: thumbnailBefore)
            own.removeObject(forKey: targetBefore)
        }
    }

    private static func read(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, domain) }
    private static func write(_ key: String, _ value: CFPropertyList?) {
        CFPreferencesSetAppValue(key as CFString, value, domain)
        CFPreferencesAppSynchronize(domain)
    }
}

/// Follows the folder macOS saves screenshots to. The kernel says when something
/// in it changes, so nothing runs in between.
@MainActor
final class ScreenshotWatcher {
    /// Newest first.
    private(set) var screenshots: [Screenshot] = []
    private(set) var folder = SystemScreenshots.folder
    var onChange: () -> Void = {}
    /// Screenshots taken just now, newest first.
    var onNew: ([Screenshot]) -> Void = { _ in }

    nonisolated static let limit = 100
    private let fixedFolder: URL?
    private var source: DispatchSourceFileSystemObject?
    private var arrivals: ScreenshotArrivals?
    private var rescan: Task<Void, Never>?
    private var isRunning = false

    /// `folder`: watch this one instead of the one set in macOS (for tests).
    init(folder: URL? = nil) { fixedFolder = folder }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        follow()
    }

    func stop() {
        isRunning = false
        source?.cancel()
        source = nil
        rescan?.cancel()
        arrivals = nil
        screenshots = []
    }

    /// Picks up a folder chosen in macOS since the last look.
    func checkFolder() {
        if isRunning, source == nil || (fixedFolder ?? SystemScreenshots.folder) != folder { follow() }
    }

    private func follow() {
        source?.cancel()
        source = nil
        folder = fixedFolder ?? SystemScreenshots.folder
        arrivals = nil
        let descriptor = open(folder.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main)
            source.setEventHandler { [weak self, weak source] in
                let isGone = source.map { !$0.data.isDisjoint(with: [.delete, .rename]) } ?? false
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    if isGone { self.follow() } else { self.scan() }
                }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            self.source = source
        }
        scan()
    }

    /// Reads the folder off the main thread. macOS may mark a file a moment after
    /// writing it, hence the later looks.
    private func scan() {
        rescan?.cancel()
        let folder = folder
        rescan = Task { [weak self] in
            for wait in [30, 250, 900] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled else { return }
                let found = await Task.detached(priority: .userInitiated) { ScreenshotFolder.recent(in: folder, limit: Self.limit) }.value
                guard !Task.isCancelled, let self, self.isRunning, folder == self.folder else { return }
                self.take(found)
            }
        }
    }

    private func take(_ found: [Screenshot]) {
        let new = arrivals?.update(found, now: Date()) ?? []
        if arrivals == nil { arrivals = ScreenshotArrivals(existing: found) }
        if found != screenshots {
            screenshots = found
            onChange()
        }
        if !new.isEmpty { onNew(new) }
    }
}

enum ScreenshotClipboard {
    /// As macOS's own ⌃⇧⌘4 does it: the picture itself, which pastes everywhere.
    @discardableResult
    static func copy(_ url: URL, to board: NSPasteboard) -> Bool {
        autoreleasepool {
            guard let data = try? Data(contentsOf: url) else { return false }
            let png: Data
            if url.pathExtension.lowercased() == "png" { png = data } else {
                guard let converted = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { return false }
                png = converted
            }
            board.clearContents()
            return board.setData(png, forType: .png)
        }
    }
}
