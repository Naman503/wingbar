import XCTest
@testable import WingbarCore

final class MacHealthTests: XCTestCase {
    private let gb: UInt64 = 1_073_741_824
    private func process(_ path: String, _ size: UInt64 = 1, pid: Int32 = 10, started: UInt64 = 0) -> RunningProcess {
        RunningProcess(pid: pid, parent: 1, path: path, bytes: size * gb, started: started)
    }

    func testHelpersCountAsTheirApp() {
        let found = AppUse.group([
            process("/Applications/Claude.app/Contents/MacOS/Claude", 1),
            process("/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", 2),
            process("/Users/me/Library/x/claude.app/Contents/MacOS/claude", 1),
            process("/opt/homebrew/bin/node", 3),
            process("/opt/homebrew/bin/python3.12"), process("/Applications/Xcode.app/Contents/Developer/Library/Python.app/Contents/MacOS/Python"),
            process("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", 9), process("/usr/libexec/rapportd", 9), process("", 9),
        ])
        XCTAssertEqual(found.map(\.name), ["Claude", "Node", "Python"])
        XCTAssertEqual(found[0].bytes, 4 * gb)
        XCTAssertEqual(found[0].bundles, ["/Applications/Claude.app", "/Users/me/Library/x/claude.app"])
        XCTAssertEqual(AppUse.group([process("/Applications/Brave Browser.app/Contents/MacOS/B")])[0].shortName, "Brave")
        XCTAssertEqual(found.map(\.isApp), [true, false, false])
        XCTAssertEqual(found[2].processes.count, 2)
    }

    func testMemoryAddsUp() {
        let apps = AppUse.group([process("/Applications/A.app/Contents/MacOS/A", 6), process("/Applications/B.app/Contents/MacOS/B", 5), process("/Applications/C.app/Contents/MacOS/C", 0)])
        let over = MemoryPicture(installed: 16 * gb, wanted: 34 * gb, pressure: .tight, apps: apps)
        XCTAssertEqual(over.shown().map(\.name), ["A", "B"])
        XCTAssertEqual(over.rest, 23 * gb)
        XCTAssertEqual(over.free, 0)
        XCTAssertEqual(over.note.text, "18 GB over, so your Mac slows down")
        XCTAssertTrue(over.note.isBad)
        let calm = MemoryPicture(installed: 16 * gb, wanted: 12 * gb, pressure: .fine, apps: apps)
        XCTAssertEqual(calm.free, 4 * gb)
        XCTAssertEqual(calm.note.text, "Plenty of room")
        XCTAssertFalse(MemoryPicture(installed: 16 * gb, wanted: 20 * gb, pressure: .fine, apps: apps).note.isBad)
        // Read a moment apart, the apps can add up to more than the whole.
        XCTAssertEqual(MemoryPicture(installed: 16 * gb, wanted: 10 * gb, pressure: .fine, apps: apps).rest, 0)
    }

    func testSizes() {
        XCTAssertEqual(GB.memory(5 * gb + gb * 7 / 10), "5.7 GB")
        XCTAssertEqual(GB.memory(16 * gb), "16 GB")
        XCTAssertEqual(GB.memory(gb / 2), "500 MB")
        XCTAssertEqual(GB.storage(12_400_000_000), "12 GB")
        XCTAssertEqual(GB.storage(3_000_000_000), "3 GB")
    }

    func testForgottenServers() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func server(_ age: Double, kept: Bool = false, used: Bool = false) -> LocalServer {
            LocalServer(process: process("/opt/homebrew/bin/node", started: UInt64(1_000_000 - age)), port: 3000, name: "site", isKept: kept, isUsed: used)
        }
        XCTAssertEqual(server(3 * 86_400).since(now: now), "3 days, forgotten")
        XCTAssertEqual(server(86_400, used: true).since(now: now), "1 day, in use")
        XCTAssertFalse(server(9 * 86_400, used: true).isForgotten(now: now))
        XCTAssertEqual(server(9 * 86_400, kept: true).since(now: now), "Always on")
        XCTAssertFalse(server(9 * 86_400, kept: true).isForgotten(now: now))
        XCTAssertEqual(server(7200).since(now: now), "2 hours")
        XCTAssertFalse(server(7200).isForgotten(now: now))
    }

    func testWhatCountsAsAServer() {
        XCTAssertTrue(LocalServer.canBeServer("/opt/homebrew/bin/node"))
        XCTAssertTrue(LocalServer.canBeServer("/Applications/Xcode.app/Contents/Developer/Python.app/Contents/MacOS/Python"))
        for path in ["/usr/libexec/rapportd", "/Applications/Docker.app/Contents/MacOS/com.docker.backend", "/Users/me/Library/Android/sdk/platform-tools/adb", ""] {
            XCTAssertFalse(LocalServer.canBeServer(path), path)
        }
        XCTAssertEqual(LocalServer.port(of: [29_902, 29_901, 60_000]), 29_901)
        XCTAssertNil(LocalServer.port(of: [51_397]))
    }

    func testServerNames() {
        func name(_ folder: String, _ words: [String] = []) -> String { LocalServer.name(folder: folder, arguments: words, path: "/opt/homebrew/bin/node") }
        XCTAssertEqual(name("/Users/me/work/story-factory"), "story-factory")
        XCTAssertEqual(name("/Users/me/work/website/dist"), "website")
        XCTAssertEqual(name("/", ["node", "/Users/me/tools/bridge/index.js"]), "bridge")
        XCTAssertEqual(name("/", ["node", "--watch", "/Users/me/tools/reel-relay.mjs"]), "reel-relay")
        XCTAssertEqual(name("/"), "Node")
        XCTAssertEqual(name("/Users/me"), "Node")
    }

    func testLaunchJobs() {
        let jobs = LaunchJobs.pids(in: "PID\tStatus\tLabel\n501\t0\tcom.me.relay\n-\t0\tcom.me.off\n502\t0\tapplication.com.app.1\n503\t0\tcom.apple.Finder\n")
        XCTAssertEqual(jobs, [501])
        XCTAssertTrue(LaunchJobs.keeps(600, jobs: jobs, parents: [600: 550, 550: 501, 501: 1]))
        XCTAssertFalse(LaunchJobs.keeps(700, jobs: jobs, parents: [700: 502, 502: 1]))
        XCTAssertFalse(LaunchJobs.keeps(700, jobs: jobs, parents: [700: 700]))
    }

    func testStoppingAllLeavesOwnedOnes() {
        func process(_ pid: Int32, _ parent: Int32, _ path: String) -> RunningProcess { RunningProcess(pid: pid, parent: parent, path: path, bytes: 1, started: 0) }
        let node = "/opt/homebrew/bin/node"
        let marked = LaunchJobs.marked([
            process(10, 1, "/Applications/Claude.app/Contents/MacOS/Claude"), process(11, 10, "/bin/zsh"), process(12, 11, node),
            process(20, 1, node), process(30, 1, node), process(31, 30, node),
        ], jobs: [30])
        XCTAssertEqual(AppUse.group(marked).first { $0.name == "Node" }?.loose.processes.map(\.pid), [20])
    }

    func testDatabasesAndUsedServersAreNotForgotten() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var server = LocalServer(process: process("/opt/homebrew/bin/postgres"), port: 5432, name: "data", isKept: false, isUsed: false)
        XCTAssertFalse(server.isForgotten(now: now))
        server.process.path = "/opt/homebrew/bin/node"
        XCTAssertTrue(server.isForgotten(now: now))
        server.lastUsed = now.addingTimeInterval(-3600)
        XCTAssertFalse(server.isForgotten(now: now))
    }

    func testOldSettingsGetTheMacTab() throws {
        let old = try JSONDecoder().decode(WingPreferences.self, from: Data(#"{"screenshotShelf":true}"#.utf8))
        XCTAssertTrue(old.shelfMac && old.shelfMacWarns && old.screenshotShelf)
    }
}
