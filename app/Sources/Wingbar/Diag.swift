import Foundation

/// Plain-text diagnostics in ~/Library/Logs/Wingbar (moves.log, wing.log),
/// each kept to its last ~200 KB. For explaining what Wingbar decided and why.
enum Diag {
    static func log(_ name: String, _ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Wingbar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        let data = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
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
