import AppKit
import CryptoKit
import SwiftUI
import WingbarCore

/// `Wingbar --check-shelf=<folder>` tries the shelf on a folder of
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
        if CommandLine.arguments.contains("--only-mac") {
            await mac(of: shelf, in: folder, out: out, expect: expect)
            settingsPicture(to: out.appendingPathComponent("settings.png"))
            exit(isOK ? 0 : 1)
        }
        await sleep(1.5)
        expect("nothing shows for the screenshots already there", shelf.state.mode == "closed")
        let resting = megabytes()

        // A new one, written as macOS does it: hidden first, then renamed.
        let sources = ScreenshotFolder.recent(in: folder, limit: 20)
        guard let source = sources.first(where: { !$0.isRecording }) else { print("FAIL no screenshots in the folder"); exit(1) }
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
        expect("macOS really has it on screen", shelf.isReallyShown && shelf.repairs == 0)
        picture(shelf.state.content, to: out.appendingPathComponent("peek.png"))
        await sleep(2.2)
        expect("and goes away by itself", shelf.state.mode == "closed")

        let opened = Date()
        shelf.open()
        print(String(format: "     opened in %.0f ms", Date().timeIntervalSince(opened) * 1000))
        for i in 1...3 {
            await sleep(0.06)
            picture(shelf.state.content, to: out.appendingPathComponent("opening-\(i).png"), isMoving: true)
        }
        shelf.close()
        await sleep(0.08)
        let half = shelf.shownSize
        shelf.open()
        expect("opened again while folding away, it goes on from there", half.height > 5 && half.height < ShelfView.size(in: 1512).height && abs(shelf.shownSize.height - half.height) < 60)
        await sleep(0.8)
        shelf.close()
        await sleep(0.6)
        let again = Date()
        shelf.open()
        shelf.state.content?.layoutSubtreeIfNeeded()
        let ready = tiles(in: shelf.state.content)
        for tile in ready where !tile.hasPicture { print("     not ready:", tile.shot?.url.lastPathComponent ?? "-") }
        expect(String(format: "opened again, the pictures are there at once (%.0f ms)", Date().timeIntervalSince(again) * 1000), !ready.isEmpty && ready.allSatisfy(\.hasPicture))
        await sleep(1.2)
        let tiles = tiles(in: shelf.state.content)
        expect("the shelf opens with the newest first", tiles.contains { $0.shot?.url.lastPathComponent == "new.png" })
        for tile in tiles where !tile.hasPicture { print("     no picture:", tile.shot?.url.lastPathComponent ?? "-") }
        expect("every picture is there", !tiles.isEmpty && tiles.allSatisfy(\.hasPicture))
        let open = megabytes()
        let first = tiles.min { $0.frame.minX < $1.frame.minX }
        first?.setHovered(true)
        await sleep(0.2)
        expect("hovering shows its buttons along the top", first?.capsule?.subviews.count == 4 && first?.capsule?.frame.minY == 6)
        picture(shelf.state.content, to: out.appendingPathComponent("open.png"))
        board.clearContents()
        if tiles.count > 1 {
            _ = tiles.first { $0 !== first && $0.shot?.isRecording == false }?.accessibilityPerformPress()
            expect("pressing one copies it", board.data(forType: .png) != nil)
        }
        first?.setHovered(false)
        if let view = shelfView(in: shelf.state.content), view.contents.shots.count > 2 {
            view.pick(view.contents.shots[0])
            view.pick(view.contents.shots[2])
            let tile = Self.tiles(in: view).first { $0.shot == view.contents.shots[2] }
            expect("dragging a picked one takes all picked", tile?.dragged().count == 2)
            let other = Self.tiles(in: view).first { $0.shot == view.contents.shots[1] }
            expect("dragging another takes only that one", other?.dragged().count == 1)
            expect("picked files are copied together", shelf.copyFiles(view.picked.map(\.url)) && board.readObjects(forClasses: [NSURL.self])?.count == 2)
            await sleep(0.3)
            picture(shelf.state.content, to: out.appendingPathComponent("picked.png"))
            view.picked.forEach(view.pick)
        }
        try? FileManager.default.removeItem(at: new)
        let deleted = Date()
        func isShown() -> Bool { Self.tiles(in: shelf.state.content).contains { $0.shot?.url.lastPathComponent == "new.png" } }
        while isShown(), Date().timeIntervalSince(deleted) < 5 { await sleep(0.01) }
        print(String(format: "     gone %.0f ms after it was deleted", Date().timeIntervalSince(deleted) * 1000))
        expect("one that is deleted leaves the shelf", !isShown() && shelf.state.mode == "open")
        picture(shelf.state.content, to: out.appendingPathComponent("copied.png"))
        await tabs(of: shelf, board: board, in: folder, out: out, expect: expect)
        shelf.close()
        await sleep(0.6)
        expect("it folds away and lets go of everything", shelf.state.content == nil)
        shelf.open()
        shelf.losePanel()
        expect("a panel macOS lost is noticed", !shelf.isReallyShown)
        await sleep(0.7)
        expect("and replaced, with everything on it", shelf.isReallyShown && shelf.repairs == 1 && !Self.tiles(in: shelf.state.content).isEmpty)
        shelf.close()
        await sleep(0.6)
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
        if #available(macOS 15.4, *) { print("     clipboard access (0 not asked yet, 1 asks, 2 allowed, 3 refused):", NSPasteboard.general.accessBehavior.rawValue) }
        settingsPicture(to: out.appendingPathComponent("settings.png"))
        exit(isOK ? 0 : 1)
    }

    /// The other tabs, the large preview, reading text and hiding details.
    private static func tabs(of shelf: ShelfController, board: NSPasteboard, in folder: URL, out: URL, expect: (String, Bool) -> Void) async {
        guard let view = shelfView(in: shelf.state.content) else { return expect("the shelf is there", false) }
        func weigh(_ stage: String) { print(String(format: "     memory after %@: %.1f MB", stage, megabytes())) }
        weigh("screenshots")
        view.choose(.downloads)
        await sleep(1.2)
        if case let .files(files) = view.contents.downloads { expect("downloads are listed, unfinished ones left out", files.count == 7) } else { expect("downloads are listed", false) }
        picture(shelf.state.content, to: out.appendingPathComponent("downloads.png"))
        weigh("downloads")
        let row = { view.subviews.compactMap { $0 as? RowScrollView }.first }
        let card = { row()?.documentView?.subviews.compactMap { $0 as? FileCard }.first { $0.url.lastPathComponent == "Notes.txt" } }
        row()?.offset = 200
        let kept = card(), late = folder.appendingPathComponent("downloads/Late.txt")
        try? Data("late".utf8).write(to: late)
        await sleep(2.6)
        expect("a new download joins the row, which stays where it was scrolled to",
               row()?.documentView?.subviews.count == 8 && row()?.offset == 200 && kept != nil && card() === kept)
        try? FileManager.default.removeItem(at: late)

        for text in ["Can you send me the updated price list?", "git push origin HEAD:dev", "https://example.com/orders", "Meeting moved to 4 pm on Tuesday"].reversed() {
            board.clearContents()
            board.setString(text, forType: .string)
            shelf.clipboard.look()
        }
        board.clearContents()
        board.setString("a secret", forType: .string)
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        shelf.clipboard.look()
        view.choose(.texts)
        await sleep(0.4)
        expect("copied text is listed, secrets left out", view.contents.texts.map(\.text).first == "Can you send me the updated price list?" && view.contents.texts.count == 4)
        picture(shelf.state.content, to: out.appendingPathComponent("texts.png"))
        weigh("texts")
        for i in 0..<300 {
            // As copied one at a time, with what each needed let go of in between.
            autoreleasepool {
                board.clearContents()
                board.setString("Piece \(i)", forType: .string)
                shelf.clipboard.look()
            }
            if i % 20 == 0 { await sleep(0.01) }
        }
        let long = { view.subviews.compactMap { $0 as? RowScrollView }.first }
        let few = long()?.documentView?.subviews.count ?? 0
        long()?.offset = 200 * 152
        await sleep(0.1)
        let there = long()?.documentView?.subviews.compactMap { $0 as? TextCard } ?? []
        expect("of 304 texts only those in sight are drawn", view.contents.texts.count == 304 && few > 3 && few < 12 && there.count < 14 && there.contains { $0.item == view.contents.texts[200] })
        picture(shelf.state.content, to: out.appendingPathComponent("texts-far.png"))
        weigh("300 texts")
        let sealed = out.appendingPathComponent("Texts.sealed"), key = SymmetricKey(size: .bits256), saved = view.contents.texts
        let vault = TextVault(file: sealed, key: key)
        _ = await vault.load()
        vault.save(saved, andWait: true)
        let raw = (try? Data(contentsOf: sealed)) ?? Data(), back = await TextVault(file: sealed, key: key).load()
        expect("texts come back after a restart", back?.map(\.text) == saved.map(\.text))
        expect("and can't be read from the file", !raw.isEmpty && raw.range(of: Data("price list".utf8)) == nil && raw.range(of: Data("Piece".utf8)) == nil)
        vault.save([], andWait: true)
        expect("and are deleted with the list", !FileManager.default.fileExists(atPath: sealed.path))
        // Deleting before the saved texts are back in the list has to count too.
        let isThere = { FileManager.default.fileExists(atPath: sealed.path) }
        func watch() -> (ClipboardWatcher, TextVault) {
            vault.save(saved, andWait: true)
            let own = TextVault(file: sealed, key: key), watcher = ClipboardWatcher(board: board, vault: own)
            watcher.start()
            return (watcher, own)
        }
        // The vault does one thing after another: after the first of these the list is loaded, after the second it's written.
        func settle(_ vault: TextVault) async { for _ in 0..<3 { _ = await vault.load() } }
        var (watcher, own) = watch()
        watcher.forget(saved[5].text)
        await settle(own)
        let onDisk = await own.load()
        expect("a text taken off before the list is loaded stays off", watcher.texts.items.count == saved.count - 1 && onDisk?.count == saved.count - 1 && onDisk?.contains(saved[5]) == false)
        watcher.stop()
        await settle(own)
        (watcher, own) = watch()
        watcher.forget(nil)
        await settle(own)
        expect("a list cleared before it's loaded stays empty", watcher.texts.items.isEmpty && !isThere())
        watcher.stop()
        await settle(own)
        var cameBack = 0
        for i in 0..<20 {
            (watcher, own) = watch()
            // At different moments of the loading.
            for _ in 0..<i { await Task.yield() }
            watcher.stop()
            watcher.start()
            await settle(own)
            if !watcher.texts.items.isEmpty || isThere() { cameBack += 1 }
            watcher.stop()
            await settle(own)
        }
        expect("turned off and on while loading, nothing comes back (\(cameBack) of 20)", cameBack == 0)

        let files = (try? DownloadsFolder.recent(in: folder.appendingPathComponent("downloads"), limit: 2)) ?? []
        board.clearContents()
        board.writeObjects(files.map { $0.url as NSURL })
        shelf.parked.take(board)
        view.choose(.parked)
        view.setDropping(true)
        await sleep(0.9)
        expect("dropped files are parked", view.contents.parked.count == 2)
        picture(shelf.state.content, to: out.appendingPathComponent("parked.png"))
        weigh("parked")
        view.setDropping(false)
        shelf.unpark(view.contents.parked)
        expect("and stay in their folder when let go", view.contents.parked.isEmpty && files.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })

        view.choose(.shots)
        let page = Screenshot(url: folder.appendingPathComponent("text.png"), taken: Date())
        shelf.preview.rest(on: page, below: NSRect(x: -20_000, y: 800, width: 800, height: 240), screen: NSRect(x: 0, y: 0, width: 1500, height: 950))
        await sleep(1.1)
        expect("resting on a picture shows it large", shelf.preview.shot == page)
        picture(shelf.preview.panel.contentView, to: out.appendingPathComponent("preview.png"))
        let shown = megabytes()
        shelf.preview.rest(on: nil, below: .zero, screen: .zero)
        await sleep(0.3)
        expect("and leaving it puts it away", shelf.preview.shot == nil)

        let started = Date(), light = megabytes()
        let found = await PictureReader.read(page.url)
        print(String(format: "     read the text in %.1f s; memory %.1f MB before, %.1f after (%.1f with the large preview)", Date().timeIntervalSince(started), light, megabytes(), shown))
        expect("it reads the text in a picture", found?.text.contains("Order details") == true)
        expect("and finds the phone, code and email", found?.hidden.count == 3)

        weigh("the large preview")
        // In the app this window has its own process; its memory is not the shelf's.
        guard let editor = HideEditor(page, on: NSScreen.screens[0], onSave: { _ in }) else { return expect("the hide window opens", false) }
        editor.window.setFrameOrigin(NSPoint(x: -20_000, y: 0))
        editor.look()
        for _ in 0..<150 where editor.canvas.boxes.isEmpty { await sleep(0.1) }
        await sleep(0.2)
        if let content = editor.window.contentView, let image = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("hide.png"))
        }
        weigh("the hide window")
        await turned(page.url, in: folder, out: out, expect: expect)
        for style in [Hiding.Style.cover, .blur] {
            guard let saved = Hiding.save(page.url, hiding: editor.canvas.boxes, style: style) else { expect("the hidden copy is saved", false); continue }
            let again = await PictureReader.read(saved)
            expect("\(style): nothing private can be read in the copy", again?.hidden.isEmpty == true && again?.text.contains("example.com") == false && again?.text.contains("Order details") == true)
            expect("\(style): the copy counts as a screenshot", ScreenshotFolder.isScreenCapture(saved))
            let kept = out.appendingPathComponent("hidden-\(style).png")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: saved, to: kept)
        }
    }

    /// The Mac tab. It reads this Mac, but stops and clears only what it made itself.
    private static func mac(of shelf: ShelfController, in folder: URL, out: URL, expect: (String, Bool) -> Void) async {
        func draw(_ name: String) { picture(shelf.state.content, to: out.appendingPathComponent("mac-\(name).png")) }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        helper.arguments = ["python3", "-m", "http.server", "8973", "--bind", "127.0.0.1"]
        helper.currentDirectoryURL = folder
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try? helper.run()
        await sleep(1.5)

        let light = megabytes()
        shelf.open(.mac)
        for _ in 0..<60 where shelf.mac.processor == nil { await sleep(0.1) }
        await sleep(0.6)
        guard let view = shelfView(in: shelf.state.content)?.mac, let memory = shelf.mac.memory else { return expect("the Mac tab opens", false) }
        expect("memory adds up", memory.wanted > 0 && memory.apps.reduce(0) { $0 + $1.bytes } < memory.wanted * 5 / 4)
        print("     \(GB.memory(memory.wanted)) wanted of \(GB.memory(memory.installed)), pressure \(memory.pressure); " + memory.shown().map { "\($0.name) \(GB.memory($0.bytes))" }.joined(separator: ", "))
        expect("processor and storage are read", shelf.mac.processor.map { (0...1).contains($0) } == true && (shelf.mac.disk?.free ?? 0) > 0)
        draw("home")
        if let first = memory.shown().first(where: { !MacMonitor.running($0).isEmpty }) {
            view.pick(first.id)
            await sleep(0.5)
            draw("app")
            view.pick(nil)
        }
        if let tool = memory.shown().first(where: { !$0.isApp }) {
            view.pick(tool.id)
            await sleep(0.3)
            draw("tool")
            let loose = tool.loose.processes.count
            print("     \(tool.name): \(loose) of \(tool.processes.count) could be stopped")
            for title in ["Stop…", "Stop the other…", "Stop the other \(loose)…"] { _ = pill(title, in: view)?.accessibilityPerformPress() }
            await sleep(0.3)
            expect("tools are never stopped without asking", loose == 0 || pill("Cancel", in: view) != nil)
            draw("tool-ask")
            view.pick(nil)
        }

        view.go(.servers)
        await sleep(0.4)
        draw("servers")
        let own = shelf.mac.servers?.first { $0.port == 8973 }
        expect("a new server is found", own != nil && own?.isKept == false)
        print("     servers: " + (shelf.mac.servers ?? []).map { "\($0.name):\($0.port) \($0.since(now: Date()))" }.joined(separator: "; "))
        if let own {
            var other = own.process
            other.started += 1
            expect("a pid that went to another is left alone", !MacMonitor.end(other) && MacReader.process(own.process.pid) != nil)
            let card = serverCard(8973, in: view)
            _ = card?.buttons().first { $0.accessibilityLabel() == "Stop it…" }?.accessibilityPerformPress()
            card?.buttons().first { $0.accessibilityLabel() == "Stop it…" }?.performClick(nil)
            let yes = pill("Yes, stop \(own.name)", in: shelf.state.content)
            _ = yes?.accessibilityPerformPress()
            await sleep(0.3)
            expect("one server is asked about too, and a double click isn't a yes", yes != nil && MacReader.process(own.process.pid) != nil && shelf.mac.stopping.isEmpty)
            draw("stop")
            await sleep(0.5)
            await shelf.mac.read(withServers: true)
            _ = pill("Yes, stop \(own.name)", in: shelf.state.content)?.accessibilityPerformPress()
            let asked = Date()
            while MacReader.process(own.process.pid) != nil || shelf.mac.servers?.contains(where: { $0.id == own.id }) == true, Date().timeIntervalSince(asked) < 6 { await sleep(0.1) }
            print(String(format: "     stopped and off the list after %.1f s", Date().timeIntervalSince(asked)))
            expect("it stops", MacReader.process(own.process.pid) == nil && !helper.isRunning)
            expect("and leaves the list", shelf.mac.servers?.contains { $0.id == own.id } == false)
        }
        if helper.isRunning { helper.terminate() }

        let home = folder.appendingPathComponent("home"), files = FileManager.default
        let cache = home.appendingPathComponent(".npm/_cacache"), outside = folder.appendingPathComponent("outside"), linked = home.appendingPathComponent("Library/Caches/pip")
        try? files.removeItem(at: home)
        for place in [cache, outside, linked.deletingLastPathComponent()] { try? files.createDirectory(at: place, withIntermediateDirectories: true) }
        try? Data(count: 3_000_000).write(to: cache.appendingPathComponent("a"))
        try? Data(count: 10).write(to: outside.appendingPathComponent("mine"))
        try? files.createSymbolicLink(at: linked, withDestinationURL: outside)
        try? files.createSymbolicLink(at: cache.appendingPathComponent("link"), withDestinationURL: outside)
        let real = StoragePlace.all(home: home.resolvingSymlinksInPath()).first { $0.id == "builds" }!
        expect("a cache is measured", (3_000_000..<3_200_000).contains(real.measured() ?? 0))
        expect("a cache is emptied, its folder stays", StoragePlace.empty(cache.resolvingSymlinksInPath()) && (try? files.contentsOfDirectory(atPath: cache.path)) == [])
        expect("a folder that is a link isn't touched", !StoragePlace.empty(linked) && files.fileExists(atPath: outside.appendingPathComponent("mine").path))
        try? files.removeItem(at: home)
        try? files.removeItem(at: outside)

        expect("a build under way is noticed, a dev server isn't one",
               StoragePlace.isBuilding(program: "ruby", words: ["ruby", "/opt/homebrew/Library/Homebrew/brew.rb", "upgrade"]) && StoragePlace.isBuilding(program: "node", words: ["node", "/opt/homebrew/bin/npm", "ci"])
                   && !StoragePlace.isBuilding(program: "node", words: ["node", "/opt/homebrew/bin/npm", "run", "dev"]))
        view.go(.storage)
        let started = Date()
        while shelf.mac.isMeasuring, Date().timeIntervalSince(started) < 75 { await sleep(0.2) }
        await sleep(0.6)
        print(String(format: "     storage measured in %.0f s: ", Date().timeIntervalSince(started)) + shelf.mac.places.map { "\($0.name) \(GB.storage($0.bytes ?? 0))" }.joined(separator: ", "))
        expect("storage is measured", !shelf.mac.isMeasuring)
        draw("storage")
        _ = pill("Clean up", in: view)?.accessibilityPerformPress()
        await sleep(0.3)
        expect("nothing is cleared without asking", pill("Cancel", in: view) != nil && shelf.mac.cleaning == nil)
        draw("clean")

        let gb: UInt64 = 1_073_741_824
        view.go(.home)
        shelf.mac.pretend(memory: MemoryPicture(installed: 16 * gb, wanted: 10 * gb, pressure: .fine, apps: Array(memory.apps.prefix(2))), processor: 0.12, disk: .init(free: 148_000_000_000, total: 494_000_000_000), servers: [])
        await sleep(0.6)
        draw("calm")
        print(String(format: "     memory: %.1f MB before the tab, %.1f with it", light, megabytes()))
        let cost = processorSeconds()
        await shelf.mac.read(withServers: true)
        print(String(format: "     one full reading takes %.0f ms of processor", (processorSeconds() - cost) * 1000))
        shelf.close()
        await sleep(0.6)
        if let use = await shelf.mac.largestIdleApp() {
            shelf.showWarning(use)
            await sleep(0.7)
            expect("the warning shows", shelf.state.mode == "peek")
            draw("warning")
            _ = pill("Not now", in: shelf.state.content)?.accessibilityPerformPress()
            await sleep(0.5)
            expect("and goes away", shelf.state.mode == "closed")
        }
        let idle = processorSeconds()
        await sleep(4)
        print(String(format: "     processor while closed: %.1f ms in 4 s", (processorSeconds() - idle) * 1000))
    }

    private static func serverCard(_ port: UInt16, in view: NSView) -> ServerCard? {
        if let card = view as? ServerCard { return card.server.port == port ? card : nil }
        return view.subviews.lazy.compactMap { serverCard(port, in: $0) }.first
    }

    private static func pill(_ title: String, in view: NSView?) -> Pill? {
        guard let view, !view.isHidden else { return nil }
        if let pill = view as? Pill, pill.accessibilityLabel() == title { return pill }
        return view.subviews.lazy.compactMap { pill(title, in: $0) }.first
    }

    /// A picture stored on its side, as phones do, is covered where it's shown.
    private static func turned(_ page: URL, in folder: URL, out: URL, expect: (String, Bool) -> Void) async {
        let url = folder.appendingPathComponent(".turned.jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let source = CGImageSourceCreateWithURL(page as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: image.height, height: image.width, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return expect("turned picture made", false) }
        // Turned left, with the note to show it turned right (orientation 6).
        context.translateBy(x: CGFloat(image.height), y: 0)
        context.rotate(by: .pi / 2)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let side = context.makeImage(), let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return expect("turned picture made", false) }
        CGImageDestinationAddImage(destination, side, [kCGImagePropertyOrientation: 6] as CFDictionary)
        CGImageDestinationFinalize(destination)
        let found = await PictureReader.read(url)
        guard found?.hidden.count == 3, let saved = Hiding.save(url, hiding: found?.hidden ?? [], style: .cover) else { return expect("a turned picture is read", false) }
        let again = await PictureReader.read(saved)
        expect("a turned picture is covered in the right place", again?.hidden.isEmpty == true && again?.text.contains("example.com") == false && again?.text.contains("Order details") == true)
        let kept = out.appendingPathComponent("hidden-turned.png")
        try? FileManager.default.removeItem(at: kept)
        try? FileManager.default.moveItem(at: saved, to: kept)
    }

    private static func shelfView(in view: NSView?) -> ShelfView? {
        (view as? ShelfView) ?? view?.subviews.lazy.compactMap { shelfView(in: $0) }.first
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
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: 0, width: 640, height: 820), styleMask: [.borderless], backing: .buffered, defer: false)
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
