import AppKit
import SwiftUI
import WingbarCore

/// `Wingbar --check-shelf=<folder>` tries the screenshot shelf on a folder of
/// copies, out of sight, then quits: pictures of it go to <folder>/check, times
/// and memory to the terminal. Nothing else of Wingbar starts.
@MainActor
enum ShelfCheck {
    nonisolated private static var folder: URL? {
        CommandLine.arguments.first { $0.hasPrefix("--check-shelf=") }.map { URL(fileURLWithPath: String($0.dropFirst(14)), isDirectory: true) }
    }
    nonisolated static var isAsked: Bool { folder != nil }

    nonisolated static func run() -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task { await check(folder!) }
            app.run()
        }
        exit(0)
    }

    private static func check(_ folder: URL) async {
        var isOK = true
        func expect(_ what: String, _ passed: Bool) {
            isOK = isOK && passed
            print("\(passed ? "ok  " : "FAIL") \(what)")
        }
        let out = folder.appendingPathComponent("check")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let before = megabytes()
        let shelf = ShelfController(checking: folder)
        var prefs = WingPreferences()
        prefs.screenshotShelf = true
        prefs.screenshotSavesAtOnce = false
        prefs.screenshotPeek = 2
        shelf.apply(prefs)
        await sleep(1.5)
        expect("nothing shows for the screenshots already there", shelf.state.mode == "closed")
        let resting = megabytes()

        // A new one, written as macOS does it: hidden first, then renamed.
        let sources = ScreenshotFolder.recent(in: folder, limit: 20)
        guard let source = sources.first else { print("FAIL no screenshots in the folder"); exit(1) }
        let hidden = folder.appendingPathComponent(".new.png"), new = folder.appendingPathComponent("new.png")
        try? Data(contentsOf: source.url).write(to: hidden)
        setxattr(hidden.path, "com.apple.metadata:kMDItemIsScreenCapture", "1", 1, 0, 0)
        let started = Date()
        rename(hidden.path, new.path)
        while shelf.state.mode != "peek", Date().timeIntervalSince(started) < 5 { await sleep(0.01) }
        print(String(format: "     shown %.0f ms after it was saved", Date().timeIntervalSince(started) * 1000))
        expect("a new screenshot shows under the notch", shelf.state.mode == "peek")
        let board = NSPasteboard(name: .init("wingbar-check"))
        expect("and is copied as a picture", board.data(forType: .png)?.count == (try? Data(contentsOf: new))?.count)
        await sleep(0.6)
        picture(shelf.state.content, to: out.appendingPathComponent("peek.png"))
        await sleep(2.2)
        expect("and goes away by itself", shelf.state.mode == "closed")

        let opened = Date()
        shelf.open()
        print(String(format: "     opened in %.0f ms", Date().timeIntervalSince(opened) * 1000))
        for i in 1...5 {
            await sleep(0.04)
            picture(shelf.state.content, to: out.appendingPathComponent("opening-\(i).png"), isMoving: true)
        }
        await sleep(1.2)
        let tiles = tiles(in: shelf.state.content)
        expect("the shelf opens with the newest first", tiles.contains { $0.shot?.url.lastPathComponent == "new.png" })
        expect("every picture is there", !tiles.isEmpty && tiles.allSatisfy(\.hasPicture))
        let open = megabytes()
        tiles.min { $0.frame.minX < $1.frame.minX }?.showButtons()
        await sleep(0.2)
        expect("hovering shows its buttons", tiles.contains { $0.subviews.contains { $0 is NSStackView && $0.frame.height > 20 && $0.subviews.count == 3 } })
        picture(shelf.state.content, to: out.appendingPathComponent("open.png"))
        board.clearContents()
        if tiles.count > 1 {
            _ = tiles[1].accessibilityPerformPress()
            expect("pressing one copies it", board.data(forType: .png) != nil)
        }
        try? FileManager.default.removeItem(at: new)
        let deleted = Date()
        func isShown() -> Bool { Self.tiles(in: shelf.state.content).contains { $0.shot?.url.lastPathComponent == "new.png" } }
        while isShown(), Date().timeIntervalSince(deleted) < 5 { await sleep(0.01) }
        print(String(format: "     gone %.0f ms after it was deleted", Date().timeIntervalSince(deleted) * 1000))
        expect("one that is deleted leaves the shelf", !isShown() && shelf.state.mode == "open")
        picture(shelf.state.content, to: out.appendingPathComponent("copied.png"))
        shelf.close()
        await sleep(0.6)
        expect("it folds away and lets go of everything", shelf.state.content == nil)
        shelf.open()
        shelf.close()
        shelf.open()
        await sleep(0.6)
        expect("opening it again while it folds keeps it open", shelf.state.mode == "open" && shelf.state.content != nil)
        shelf.close()
        for _ in 0..<15 {
            shelf.open()
            await sleep(0.25)
            shelf.close()
        }
        board.releaseGlobally()
        await sleep(3)
        let cpu = processorSeconds()
        await sleep(5)
        print(String(format: "     memory: %.1f MB before, %.1f resting, %.1f open, %.1f closed after 16 openings", before, resting, open, megabytes()))
        print(String(format: "     processor while closed: %.1f ms in 5 s", (processorSeconds() - cpu) * 1000))
        settingsPicture(to: out.appendingPathComponent("settings.png"))
        exit(isOK ? 0 : 1)
    }

    private static func sleep(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private static func tiles(in view: NSView?) -> [ShelfTile] {
        // A tile put aside for reuse stays in the view, hidden.
        guard let view, !view.isHidden else { return [] }
        return (view as? ShelfTile).map { [$0] } ?? view.subviews.flatMap { tiles(in: $0) }
    }

    private static func picture(_ view: NSView?, to url: URL, isMoving: Bool = false) {
        guard let view, let layer = view.layer else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let scale: CGFloat = 2
        guard let context = CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        (isMoving ? layer.presentation() ?? layer : layer).render(in: context)
        guard let image = context.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func settingsPicture(to url: URL) {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: 0, width: 640, height: 580), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: ScreenshotsTab(store: WingStore.preview))
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        if let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: url)
        }
        window.close()
    }

    /// What Activity Monitor calls Memory.
    private static func megabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }
}
