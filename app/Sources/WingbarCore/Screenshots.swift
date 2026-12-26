import Foundation

/// A screenshot or screen recording macOS saved.
public struct Screenshot: Equatable, Hashable, Sendable {
    public let url: URL
    public let taken: Date

    public init(url: URL, taken: Date) {
        self.url = url
        self.taken = taken
    }

    public var isRecording: Bool { ScreenshotFolder.movieExtensions.contains(url.pathExtension.lowercased()) }
}

/// Finding screenshots in the folder macOS saves them to.
public enum ScreenshotFolder {
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif"]
    static let movieExtensions: Set<String> = ["mov", "mp4"]

    /// An image or recording macOS has finished writing (it starts under a hidden name).
    public static func isImageName(_ name: String) -> Bool {
        let kind = (name as NSString).pathExtension.lowercased()
        return !name.hasPrefix(".") && (imageExtensions.contains(kind) || movieExtensions.contains(kind))
    }

    /// macOS marks its own screenshots, whatever the language or name, so other
    /// pictures in the same folder (a Desktop, say) are left out.
    public static func isScreenCapture(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            path.map { path in
                ["Capture", "Recording"].contains { getxattr(path, "com.apple.metadata:kMDItemIsScreen" + $0, nil, 0, 0, 0) >= 0 }
            } ?? false
        }
    }

    /// The newest screenshots in `folder`, newest first.
    public static func recent(in folder: URL, limit: Int, isCapture: (URL) -> Bool = isScreenCapture) -> [Screenshot] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        let images = files.filter { isImageName($0.lastPathComponent) }.map { url in
            Screenshot(url: url, taken: (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }.sorted { ($0.taken, $0.url.path) > ($1.taken, $1.url.path) }
        // The mark is read from the newest on, only as far as needed.
        var found: [Screenshot] = []
        for image in images where found.count < limit && isCapture(image.url) { found.append(image) }
        return found
    }

    /// Where macOS saves screenshots, from its `location` setting. Like macOS,
    /// falls back to the Desktop when nothing is set or the folder is gone.
    public static func location(setting: String?, home: URL) -> URL {
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        guard var path = setting?.trimmingCharacters(in: .whitespaces), !path.isEmpty else { return desktop }
        if path.hasPrefix("file://"), let url = URL(string: path) { path = url.path }
        if path == "~" { path = home.path } else if path.hasPrefix("~/") { path = home.path + path.dropFirst(1) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return desktop }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// "Just now", "12 min ago", "Yesterday"…: short enough to sit under a picture.
    public static func age(of date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "Just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 0 { return "\(Int(seconds / 3600)) hr ago" }
        if days == 1 { return "Yesterday" }
        if days < 7 { return "\(days) days ago" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(date, equalTo: now, toGranularity: .year) ? "d MMM" : "d MMM yyyy")
        return formatter.string(from: date)
    }
}

/// Tells a screenshot just taken from files that were there before, came back
/// from the Trash, or were copied in.
public struct ScreenshotArrivals: Sendable {
    private var known: Set<URL>
    /// Older files that turn up are not new screenshots.
    static let freshness: TimeInterval = 60

    public init(existing: [Screenshot]) {
        known = Set(existing.map(\.url))
    }

    /// The screenshots in `current` taken since the last call, newest first.
    public mutating func update(_ current: [Screenshot], now: Date) -> [Screenshot] {
        let new = current.filter { !known.contains($0.url) && now.timeIntervalSince($0.taken) < Self.freshness }
        known = Set(current.map(\.url))
        return new
    }
}
