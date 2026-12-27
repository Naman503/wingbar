import Foundation

/// Plain-text diagnostics in ~/Library/Logs/Wingbar (moves.log, wing.log),
/// each kept to its last ~200 KB. For explaining what Wingbar decided and why.
enum Diag {
    /// Written in the background, in order: a slow disk must not hold up what's being shown.
    private static let queue = DispatchQueue(label: "dev.naman.wingbar.log", qos: .utility)
    nonisolated(unsafe) private static let stamp = ISO8601DateFormatter()

    static func log(_ name: String, _ line: String) {
        let now = Date()
        queue.async { write(name, line, at: now) }
    }

    /// Waits until everything logged so far is in the files (before quitting).
    static func finish() { queue.sync {} }

    private static func write(_ name: String, _ line: String, at time: Date) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Wingbar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        let data = Data("\(stamp.string(from: time)) \(line)\n".utf8)
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int), size > 200_000 {
            try? FileManager.default.removeItem(at: file)
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }
}
