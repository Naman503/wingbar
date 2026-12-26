import XCTest
@testable import WingbarCore

final class ShelfListTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wingbar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testRecordingsCountAsScreenshots() throws {
        for (name, mark) in [("a.mov", "Recording"), ("b.png", "Capture"), ("film.mov", "")] {
            let url = folder.appendingPathComponent(name)
            try Data([1]).write(to: url)
            if !mark.isEmpty { XCTAssertEqual(setxattr(url.path, "com.apple.metadata:kMDItemIsScreen" + mark, "1", 1, 0, 0), 0) }
        }
        let found = ScreenshotFolder.recent(in: folder, limit: 10)
        XCTAssertEqual(Set(found.map(\.url.lastPathComponent)), ["a.mov", "b.png"])
        XCTAssertEqual(found.filter(\.isRecording).map(\.url.lastPathComponent), ["a.mov"])
    }

    func testDownloadsLeaveOutUnfinishedAndHiddenFiles() throws {
        for name in ["done.pdf", "going.crdownload", "film.mp4.part", ".hidden"] { try Data(count: 2000).write(to: folder.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Photos"), withIntermediateDirectories: true)
        let found = try DownloadsFolder.recent(in: folder, limit: 10)
        XCTAssertEqual(Set(found.map(\.url.lastPathComponent)), ["done.pdf", "Photos"])
        XCTAssertEqual(try DownloadsFolder.recent(in: folder, limit: 1).count, 1)
        let now = Date()
        XCTAssertEqual(DownloadedFile(url: folder.appendingPathComponent("a.pdf"), added: now, size: 2000).details(now: now), "PDF, 2 KB, Just now")
        XCTAssertEqual(DownloadedFile(url: folder.appendingPathComponent("Photos"), added: now, size: nil).details(now: now), "Folder, Just now")
        XCTAssertThrowsError(try DownloadsFolder.recent(in: folder.appendingPathComponent("missing"), limit: 1))
    }

    func testCopiedTexts() {
        var texts = CopiedTexts()
        XCTAssertFalse(texts.add(" \n", at: Date()))
        XCTAssertFalse(texts.add(String(repeating: "a", count: 300_000), at: Date()))
        for i in 0..<60 { texts.add("text \(i)", at: Date()) }
        XCTAssertEqual(texts.items.count, 50)
        texts.add("text 30", at: Date())
        XCTAssertEqual(texts.items.first?.text, "text 30")
        XCTAssertEqual(texts.items.filter { $0.text == "text 30" }.count, 1)
        texts.remove("text 30")
        XCTAssertEqual(texts.items.first?.text, "text 59")
        texts.add("two\n  lines", at: Date())
        XCTAssertEqual(texts.items[0].line, "two lines")
        XCTAssertTrue(CopiedTexts.isPrivate(types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertFalse(CopiedTexts.isPrivate(types: ["public.utf8-plain-text", "public.html"]))
    }

    func testPrivateText() {
        func found(_ line: String, before: String = "") -> [String] { PrivateText.ranges(in: line, before: before).map { String(line[$0]) } }
        XCTAssertEqual(found("Call +91 00000 00000 today"), ["+91 00000 00000"])
        XCTAssertEqual(found("Mail someone@example.com or other@example.org"), ["someone@example.com", "other@example.org"])
        XCTAssertEqual(found("Card 4242 4242 4242 4242"), ["4242 4242 4242 4242"])
        XCTAssertEqual(found("Your code is 123456."), ["123456"])
        XCTAssertEqual(found("482913", before: "Verification code"), ["482913"])
        XCTAssertEqual(found("key abcd1234efgh5678ijkl9012"), ["abcd1234efgh5678ijkl9012"])
        for key in ["sk-proj-12345678901234-abcdefghijklmnop", "12345678-1234-4abc-8def-1234567890ab", "abcdefgh-1234567890123456-ijklmnop"] {
            XCTAssertEqual(found("key \(key) end"), [key], "covered from end to end")
        }
        XCTAssertEqual(found("In 2026 we sold 1500 units at 12:30"), [])
        XCTAssertEqual(found("2026-12-27 04:43 build finished"), [])
        XCTAssertEqual(found("internationalization-and-localization"), [])
    }
}
