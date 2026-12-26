import AppKit
import Vision
import WingbarCore

/// Reads the text in a picture on this Mac, with Apple's text recognition. It
/// runs as a second, short-lived Wingbar, so the memory it needs goes with it.
enum PictureReader {
    struct Found: Codable {
        var text = ""
        /// What people usually hide, as fractions of the picture from its bottom left.
        var hidden: [CGRect] = []
    }

    private static let flag = "--read-picture"
    static var isAsked: Bool { CommandLine.arguments.dropFirst().first == flag }

    /// The second Wingbar: prints what it finds and is gone.
    static func run() -> Never {
        alarm(40)
        guard CommandLine.arguments.count > 2 else { exit(2) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        var found = Found()
        do {
            try VNImageRequestHandler(url: URL(fileURLWithPath: CommandLine.arguments[2])).perform([request])
        } catch { exit(1) }
        var before = "", lines: [String] = []
        for observation in request.results ?? [] {
            guard let best = observation.topCandidates(1).first else { continue }
            lines.append(best.string)
            for range in PrivateText.ranges(in: best.string, before: before) {
                if let box = try? best.boundingBox(for: range)?.boundingBox { found.hidden.append(box) }
            }
            before = best.string
        }
        found.text = lines.joined(separator: "\n")
        if let data = try? JSONEncoder().encode(found) { FileHandle.standardOutput.write(data) }
        exit(0)
    }

    static func read(_ url: URL) async -> Found? {
        guard let program = Bundle.main.executableURL else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let process = Process(), pipe = Pipe()
            process.executableURL = program
            process.arguments = [flag, url.path]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return try? JSONDecoder().decode(Found.self, from: data)
        }.value
    }
}
