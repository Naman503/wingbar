import XCTest
@testable import WingbarCore

final class ScreenshotTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    private func file(_ name: String, minutesAgo: Double, isCapture: Bool = true) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-minutesAgo * 60)], ofItemAtPath: url.path)
        if isCapture { XCTAssertEqual(setxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", "1", 1, 0, 0), 0) }
        return url
    }

    func testOnlyFinishedScreenshotsNewestFirst() throws {
        try file("Screenshot 1.png", minutesAgo: 30)
        try file("Bildschirmfoto 2.jpg", minutesAgo: 5)
        try file("holiday.png", minutesAgo: 1, isCapture: false)
        try file(".Screenshot 3.png", minutesAgo: 0)
        try file("Screen Recording.mov", minutesAgo: 0)
        XCTAssertEqual(ScreenshotFolder.recent(in: folder, limit: 10).map(\.url.lastPathComponent), ["Bildschirmfoto 2.jpg", "Screenshot 1.png"])
        XCTAssertEqual(ScreenshotFolder.recent(in: folder, limit: 1).count, 1)
        XCTAssertEqual(ScreenshotFolder.recent(in: folder.appendingPathComponent("gone"), limit: 5), [])
    }

    func testArrivalsAreOnlyTheJustTaken() throws {
        try file("old.png", minutesAgo: 60)
        var arrivals = ScreenshotArrivals(existing: ScreenshotFolder.recent(in: folder, limit: 10))
        XCTAssertEqual(arrivals.update(ScreenshotFolder.recent(in: folder, limit: 10), now: Date()), [])
        try file("new.png", minutesAgo: 0)
        try file("restored.png", minutesAgo: 90)
        let list = ScreenshotFolder.recent(in: folder, limit: 10)
        XCTAssertEqual(arrivals.update(list, now: Date()).map(\.url.lastPathComponent), ["new.png"])
        XCTAssertEqual(arrivals.update(list, now: Date()), [], "each one is announced once")
    }

    func testLocation() {
        let home = folder!
        let desktop = home.appendingPathComponent("Desktop").path
        XCTAssertEqual(ScreenshotFolder.location(setting: nil, home: home).path, desktop)
        XCTAssertEqual(ScreenshotFolder.location(setting: "~/Missing", home: home).path, desktop)
        try? FileManager.default.createDirectory(at: home.appendingPathComponent("My Shots"), withIntermediateDirectories: true)
        XCTAssertEqual(ScreenshotFolder.location(setting: "~/My Shots", home: home).path, home.appendingPathComponent("My Shots").path)
        XCTAssertEqual(ScreenshotFolder.location(setting: home.path + "/My Shots/", home: home).path, home.appendingPathComponent("My Shots").path)
    }

    func testAge() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 15 Jan 2027, 08:00 UTC
        func age(_ seconds: Double) -> String { ScreenshotFolder.age(of: now.addingTimeInterval(-seconds), now: now, calendar: calendar) }
        XCTAssertEqual(age(5), "Just now")
        XCTAssertEqual(age(12 * 60), "12 min ago")
        XCTAssertEqual(age(3 * 3600), "3 hr ago")
        XCTAssertEqual(age(10 * 3600), "Yesterday")
        XCTAssertEqual(age(3 * 86400), "3 days ago")
        XCTAssertTrue(age(30 * 86400).contains("2026"))
    }

    func testOldPreferencesKeepTheShelfOff() throws {
        let old = try JSONDecoder().decode(WingPreferences.self, from: Data(#"{"spacing": 5}"#.utf8))
        XCTAssertEqual(old.spacing, 5)
        XCTAssertFalse(old.screenshotShelf)
        var on = old
        on.screenshotShelf = true
        on.screenshotPeek = 0
        XCTAssertEqual(try JSONDecoder().decode(WingPreferences.self, from: JSONEncoder().encode(on)), on)
    }
}
