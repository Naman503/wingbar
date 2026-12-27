import AppKit
import WingbarCore

private func rgb(_ hex: Int) -> NSColor {
    NSColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

enum MacStyle {
    static let warning = rgb(0xFFB057), calm = rgb(0x6FB0FF), track = rgb(0x343942), ink = rgb(0x07111F), button = rgb(0x2470D8)
    /// From the largest app to the smallest; on the first three only dark words can be read.
    static let ramp = [0x6FB0FF, 0x5B9CF0, 0x4A87D9, 0x3B72BD, 0x305D9B, 0x294D7F, 0x254168].map(rgb)
    static let rest = rgb(0x2B2F37), quietBlock = rgb(0x23272E), free = rgb(0x14161A)
    static let tiles = [0x8DBDFF, 0xF0B59B, 0x7FD6A0, 0xE6C667, 0xB7A6FF, 0xFF9D6B, 0xD2D7DE].map(rgb)
}

/// An app's own icon; a tool or a place gets a small coloured tile.
final class MacIcon: NSView {
    private let picture = NSImageView()

    init(size: CGFloat, bundle: String?, symbol: String, tint: Int) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        picture.frame = bounds
        addSubview(picture)
        if let bundle {
            picture.image = NSWorkspace.shared.icon(forFile: bundle)
            picture.imageScaling = .scaleProportionallyUpOrDown
            // App icons keep a margin of their own.
            picture.frame = bounds.insetBy(dx: -1.5, dy: -1.5)
        } else {
            wantsLayer = true
            layer?.cornerRadius = size * 0.28
            layer?.backgroundColor = MacStyle.tiles[tint % MacStyle.tiles.count].cgColor
            picture.image = ShelfStyle.symbol(symbol, size * 0.52, .semibold)
            picture.contentTintColor = MacStyle.ink
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// One block of the bar: an app, or a place on the disk.
struct MacBlock {
    var id: String
    var name: String
    var size: String
    var bytes: UInt64
    var bundle: String?
    var symbol = "terminal.fill"
    var tint = 0
    enum Kind { case item, rest, free }
    var kind = Kind.item
}

final class BlockView: ShelfCell {
    private(set) var block: MacBlock
    private var icon: MacIcon?
    private let name = ShelfStyle.label(11, .white, .semibold), size = ShelfStyle.label(10.5, .white, .medium)
    private var color = NSColor.clear
    var onPress: () -> Void = {}

    init(_ block: MacBlock) {
        self.block = block
        super.init(frame: .zero)
        layer?.masksToBounds = true
        [name, size].forEach(addSubview)
        if block.kind == .item {
            let icon = MacIcon(size: 17, bundle: block.bundle, symbol: block.symbol, tint: block.tint)
            addSubview(icon)
            self.icon = icon
        } else {
            setAccessibilityRole(.staticText)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ new: MacBlock, rank: Int, width: CGFloat, picked: Bool, dimmed: Bool, avoiding line: CGFloat? = nil) {
        block = new
        color = picked ? MacStyle.calm : dimmed ? MacStyle.quietBlock : new.kind == .free ? MacStyle.free : new.kind == .rest ? MacStyle.rest : MacStyle.ramp[min(rank, 6)]
        let ink = picked || (!dimmed && new.kind == .item && rank < 3) ? MacStyle.ink : new.kind == .free ? ShelfStyle.quiet : .white
        name.stringValue = new.name
        size.stringValue = new.size
        name.textColor = ink
        size.textColor = ink
        let words = ceil(max(name.fittingSize.width, size.fittingSize.width)) + 1
        // First the icon goes when it gets narrow, then the words.
        let hasWords = width >= words + 14 || (new.kind != .item && width > 50), roomy = new.kind == .item && (!hasWords || width >= words + 38)
        var hasIcon = roomy, left: CGFloat = roomy ? 31 : 8
        // The line where memory runs out stays clear of the words.
        if hasWords, let line, line > 4, line < left + words + 4 {
            if line + 7 + words <= width - 4 { (hasIcon, left) = (false, line + 7) } else if 8 + words < line - 4 { (hasIcon, left) = (false, 8) }
        }
        icon?.isHidden = !hasIcon || width < 19
        name.isHidden = !hasWords
        size.isHidden = !hasWords
        icon?.setFrameOrigin(NSPoint(x: hasWords ? 8 : (width - 17) / 2, y: 7))
        name.frame = NSRect(x: left, y: 2.5, width: min(words, width - left - 4), height: 14)
        size.frame = NSRect(x: left, y: 15, width: min(words, width - left - 4), height: 14)
        toolTip = "\(new.name), \(new.size)"
        setAccessibilityLabel("\(new.name), \(new.size)")
        recolor()
    }

    private func recolor() {
        layer?.backgroundColor = (isHovered && block.kind == .item ? color.blended(withFraction: 0.14, of: .white) ?? color : color).cgColor
    }

    override func hoverChanged() { recolor() }
    override func clicked(_ event: NSEvent?) { if block.kind == .item { onPress() } }
}

/// The bar of blocks, each as wide as what it takes.
final class BlockBar: NSView {
    private var views: [String: BlockView] = [:]
    var onPick: (String) -> Void = { _ in }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ blocks: [MacBlock], picked: String?, line: CGFloat? = nil) {
        let total = blocks.reduce(0) { $0 + Double($1.bytes) }
        let gap: CGFloat = 2, room = bounds.width - gap * CGFloat(max(blocks.count - 1, 0))
        // Room for an icon in even the smallest; the largest gives it up.
        var widths = blocks.map { total > 0 ? room * CGFloat(Double($0.bytes) / total) : 0 }
        for i in blocks.indices where blocks[i].kind == .item && widths[i] < 23 {
            guard let widest = widths.indices.max(by: { widths[$0] < widths[$1] }), widths[widest] > 80 else { break }
            widths[widest] -= 23 - widths[i]
            widths[i] = 23
        }
        let ids = Set(blocks.map(\.id))
        for (id, view) in views where !ids.contains(id) {
            view.removeFromSuperview()
            views[id] = nil
        }
        var left: CGFloat = 0
        for (i, block) in blocks.enumerated() {
            let width = widths[i]
            let frame = NSRect(x: left, y: 0, width: width, height: bounds.height)
            left += width + gap
            let old = views[block.id], view = old ?? BlockView(block)
            view.onPress = { [weak self] in self?.onPick(block.id) }
            view.show(block, rank: i, width: width, picked: picked == block.id, dimmed: picked != nil && picked != block.id, avoiding: line.map { $0 - frame.minX })
            if old != nil, window != nil, !Motion.isReduced {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.35
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    view.animator().frame = frame
                }
            } else {
                view.frame = frame
            }
            if old == nil {
                views[block.id] = view
                addSubview(view)
            }
        }
    }
}

/// A ring and two short lines.
final class MacTile: ShelfCell {
    private let ring = CAShapeLayer(), track = CAShapeLayer()
    private let big = ShelfStyle.label(12, .white, .semibold), small = ShelfStyle.label(11, ShelfStyle.quiet, .medium)
    var onPress: () -> Void = {}

    init(size: NSSize) {
        super.init(frame: NSRect(origin: .zero, size: size))
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ShelfStyle.card.cgColor
        layer?.borderWidth = 1
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: 20, y: size.height / 2), radius: 9, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: false)
        for shape in [track, ring] {
            shape.path = path
            shape.fillColor = nil
            shape.lineWidth = 3
            shape.lineCap = .round
            layer?.addSublayer(shape)
        }
        track.strokeColor = MacStyle.track.cgColor
        big.frame = NSRect(x: 38, y: 3.5, width: size.width - 44, height: 15)
        small.frame = NSRect(x: 38, y: 17.5, width: size.width - 44, height: 14)
        [big, small].forEach(addSubview)
        hoverChanged()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ big: String, _ small: String, _ part: Double, isBad: Bool) {
        self.big.stringValue = big
        self.small.stringValue = small
        ring.strokeEnd = min(max(part, 0.02), 1)
        ring.strokeColor = (isBad ? MacStyle.warning : MacStyle.calm).cgColor
        setAccessibilityLabel("\(small): \(big)")
    }

    override func hoverChanged() { layer?.borderColor = (isHovered ? ShelfStyle.accent : NSColor(white: 1, alpha: 0.13)).cgColor }
    override func pressChanged() { Motion.scale(layer, to: isPressed ? 0.97 : 1, response: 0.2) }
    override func clicked(_ event: NSEvent?) { onPress() }
}

/// What was picked, and what can be done about it. Anything that loses work asks once more here.
final class MacDetail: NSView {
    struct Choice { var title: String; var isMain = false; var run: () -> Void }
    override var isFlipped: Bool { true }

    init(size: NSSize, icon: MacIcon, title: String, text: String, choices: [Choice], onClose: @escaping () -> Void) {
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = ShelfStyle.card.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.13).cgColor
        icon.setFrameOrigin(NSPoint(x: 9, y: 7.5))
        addSubview(icon)
        let close = ShelfButton(symbol: "xmark", label: "Close", size: 10.5, color: ShelfStyle.quiet, action: onClose)
        close.frame = NSRect(x: size.width - 31, y: 6, width: 24, height: 24)
        addSubview(close)
        var right = close.frame.minX - 4
        for choice in choices.reversed() {
            let pill = Pill(choice.title, fill: choice.isMain ? MacStyle.button : .clear, ink: choice.isMain ? .white : rgb(0xD2D7DE), action: choice.run)
            right -= pill.frame.width
            pill.setFrameOrigin(NSPoint(x: right, y: 5))
            right -= 2
            addSubview(pill)
        }
        let name = ShelfStyle.label(12, .white, .semibold), about = ShelfStyle.label(12, ShelfStyle.quiet, .medium)
        name.stringValue = title
        about.stringValue = text
        name.frame = NSRect(x: 39, y: 10, width: ceil(name.fittingSize.width) + 1, height: 16)
        about.frame = NSRect(x: name.frame.maxX + 5, y: 10, width: max(0, right - name.frame.maxX - 13), height: 16)
        about.toolTip = text
        [name, about].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A server that waits for connections, by its port.
final class ServerCard: ShelfCard {
    let server: LocalServer
    private let since: NSTextField
    private let run: (ServerCard.Action) -> Void
    enum Action { case open, stop, keep }

    init(_ server: LocalServer, now: Date, run: @escaping (Action) -> Void) {
        self.server = server
        self.run = run
        since = ShelfStyle.label(11, server.isForgotten(now: now) ? MacStyle.warning : ShelfStyle.quiet, .medium)
        super.init(frame: .zero)
        let port = ShelfStyle.label(17, .white, .semibold), name = ShelfStyle.label(12, .white, .medium)
        port.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        port.stringValue = String(server.port)
        name.stringValue = server.name
        since.stringValue = server.since(now: now)
        port.frame = NSRect(x: 9, y: 61, width: 126, height: 21)
        name.frame = NSRect(x: 9, y: 23, width: 126, height: 16)
        since.frame = NSRect(x: 9, y: 8, width: 126, height: 15)
        [port, name, since].forEach(face.addSubview)
        toolTip = "\(server.name), port \(server.port), \(GB.memory(server.process.bytes))"
        setAccessibilityLabel("\(server.name), port \(server.port), \(server.since(now: now))")
        setAccessibilityHelp("Press to open it in your browser")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `isMeant`: whether the question now asked is about this one; nil when none is.
    func show(_ monitor: MacMonitor, isMeant: Bool?) {
        let runs = monitor.servers?.contains { $0.id == server.id } == true
        if !runs { since.stringValue = "Stopped" } else if monitor.stopping[server.id] != nil { since.stringValue = monitor.ignores(server) ? "Didn't stop" : "Stopping…" }
        alphaValue = !runs ? 0.4 : isMeant == false ? 0.3 : 1
    }

    override func buttons() -> [ShelfButton] {
        [ShelfButton(symbol: "stop.fill", label: "Stop it…", size: 11) { [run] in run(.stop) }]
            + (server.isKept ? [] : [ShelfButton(symbol: "infinity", label: "Leave it running, always", size: 11) { [run] in run(.keep) }])
            + [ShelfButton(symbol: "arrow.up.forward", label: "Open in the browser", size: 11) { [run] in run(.open) }]
    }

    override func clicked(_ event: NSEvent?) { run(.open) }
}

/// The Mac tab: what fills the memory, and what else needs care.
final class MacView: NSView {
    enum Page { case home, servers, storage }
    private(set) var page = Page.home
    private(set) var picked: String?
    /// Asked once more before work could be lost.
    /// What it is about is part of it, so a new reading in between changes nothing.
    private enum Question {
        case quit(AppUse), force(AppUse), clean(StoragePlace), stop([LocalServer], byForce: Bool)
        var servers: [LocalServer]? { if case let .stop(list, _) = self { list } else { nil } }
    }
    private var question: Question?
    private var askedAt = Date.distantPast
    let monitor: MacMonitor
    private weak var host: ShelfHost?
    /// Puts these beside the pin.
    private let onTools: ([Pill]) -> Void
    private let onPage: () -> Void

    private static let top = ShelfView.room
    private var inner: CGFloat { bounds.width - ShelfView.margin * 2 }
    private let title = ShelfStyle.label(11, .white, .semibold), text = ShelfStyle.label(11, ShelfStyle.quiet, .medium), note = ShelfStyle.label(11, ShelfStyle.quiet, .medium)
    private let bar: BlockBar
    private let mark = NSView(), markText = ShelfStyle.label(11, .white, .semibold)
    private var tiles: [MacTile] = []
    private var detail: MacDetail?
    private var detailKey = ""
    private var back: ShelfButton!
    private var cards: RowScrollView?
    private var shownServers: [String] = []
    private var toolsKey = ""

    init(frame: NSRect, monitor: MacMonitor, host: ShelfHost?, onTools: @escaping ([Pill]) -> Void, onPage: @escaping () -> Void) {
        self.monitor = monitor
        self.host = host
        self.onTools = onTools
        self.onPage = onPage
        bar = BlockBar(frame: NSRect(x: ShelfView.margin, y: Self.top + 15, width: frame.width - ShelfView.margin * 2, height: 31))
        super.init(frame: frame)
        wantsLayer = true
        back = ShelfButton(symbol: "chevron.left", label: "Back", size: 10, color: .white) { [weak self] in self?.go(.home) }
        mark.wantsLayer = true
        mark.layer?.backgroundColor = NSColor.white.cgColor
        note.alignment = .right
        markText.alignment = .right
        [title, text, note, bar, mark, markText, back].forEach { addSubview($0!) }
        bar.onPick = { [weak self] in self?.pick($0) }
        let gap = ShelfView.gap
        let count = NSWorkspace.shared.hasBattery ? 4 : 3
        let size = NSSize(width: (inner - gap * CGFloat(count - 1)) / CGFloat(count), height: 36)
        tiles = (0..<count).map { i in
            let tile = MacTile(size: size)
            tile.setFrameOrigin(NSPoint(x: ShelfView.margin + CGFloat(i) * (size.width + gap), y: Self.top + 54))
            addSubview(tile)
            return tile
        }
        tiles[0].onPress = { [weak self] in self?.go(.storage) }
        tiles[1].onPress = { [weak self] in self?.host?.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")) }
        tiles[1].toolTip = "Open Activity Monitor"
        tiles[2].onPress = { [weak self] in self?.go(.servers) }
        if count > 3 {
            tiles[3].onPress = { [weak self] in self?.host?.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!) }
            tiles[3].toolTip = "Open Battery settings"
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    // MARK: Moving around

    func go(_ new: Page) {
        page = new
        picked = nil
        question = nil
        if new == .storage { monitor.measure() }
        onPage()
        refresh()
        guard !Motion.isReduced else { return }
        layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.18), forKey: "appear")
    }

    func pick(_ id: String?) {
        picked = picked == id ? nil : id
        question = nil
        refresh()
        if picked != nil { Motion.appear(detail?.layer, delay: 0) }
    }

    private func ask(_ new: Question?) {
        question = new
        askedAt = Date()
        refresh()
    }

    /// The yes: not the second half of a double click on the button that asked.
    private func sure(_ run: @escaping (MacMonitor) -> Void) -> () -> Void {
        { [weak self] in
            guard let self, Date().timeIntervalSince(self.askedAt) > 0.6 else { return }
            self.finish(run)
        }
    }

    // MARK: Drawing

    func refresh() {
        let isServers = page == .servers
        [title, text, note, bar].forEach { $0.isHidden = isServers }
        back.isHidden = page != .storage
        if !isServers {
            cards?.removeFromSuperview()
            cards = nil
            shownServers = []
        }
        switch page {
        case .home: home()
        case .storage: storage()
        case .servers: servers()
        }
        tiles.forEach { $0.isHidden = page != .home || detail != nil }
        if !isServers {
            toolsKey = ""
            onTools([])
        }
    }

    private func caption(_ heading: String, _ words: String, _ remark: String, isBad: Bool) {
        let left = ShelfView.margin + (page == .storage ? 17 : 0)
        back.frame = NSRect(x: ShelfView.margin - 6, y: Self.top - 5, width: 20, height: 20)
        title.stringValue = heading
        text.stringValue = words
        note.stringValue = remark
        note.textColor = isBad ? MacStyle.warning : ShelfStyle.quiet
        title.frame = NSRect(x: left, y: Self.top - 2, width: ceil(title.fittingSize.width) + 1, height: 14)
        text.frame = NSRect(x: title.frame.maxX + 3, y: Self.top - 2, width: ceil(text.fittingSize.width) + 1, height: 14)
        let width = ceil(note.fittingSize.width) + 1
        note.frame = NSRect(x: bounds.width - ShelfView.margin - width, y: Self.top - 2, width: width, height: 14)
    }

    private func home() {
        mark.isHidden = true
        markText.isHidden = true
        guard let memory = monitor.memory else {
            caption("Memory", "", "", isBad: false)
            return show(nil, key: "")
        }
        let shown = memory.shown(), installed = GB.memory(memory.installed)
        let note = memory.note
        caption("Memory", memory.isOver ? "\(GB.memory(memory.wanted)) wanted" : "\(GB.memory(memory.wanted)) of \(installed) used", note.text, isBad: note.isBad)
        var tint = 0
        var blocks = shown.map { use -> MacBlock in
            tint += 1
            return MacBlock(id: use.id, name: use.shortName, size: GB.memory(use.bytes), bytes: use.bytes, bundle: use.bundles.first, tint: tint)
        }
        blocks.append(MacBlock(id: "rest", name: "Everything else", size: GB.memory(memory.rest), bytes: memory.rest, kind: .rest))
        if memory.free > 0 { blocks.append(MacBlock(id: "free", name: "Free", size: GB.memory(memory.free), bytes: memory.free, kind: .free)) }
        if !shown.contains(where: { $0.id == picked }) { picked = nil }
        bar.show(blocks, picked: picked, line: memory.isOver ? inner * CGFloat(Double(memory.installed) / Double(memory.wanted)) : nil)
        if memory.isOver {
            let x = ShelfView.margin + inner * CGFloat(Double(memory.installed) / Double(memory.wanted))
            mark.frame = NSRect(x: x - 1, y: Self.top - 2, width: 2, height: 51)
            markText.stringValue = "\(installed) fits"
            let width = ceil(markText.fittingSize.width) + 1
            // Beside the line, on the side where nothing else stands.
            let left = x - 7 - width
            markText.frame = NSRect(x: left > text.frame.maxX + 8 ? left : x + 7, y: Self.top - 2, width: width, height: 14)
            mark.isHidden = false
            markText.isHidden = markText.frame.minX < text.frame.maxX + 8 || markText.frame.maxX > self.note.frame.minX - 8
        }
        showTiles()
        guard let use = shown.first(where: { $0.id == picked }) else { return show(nil, key: "") }
        appDetail(use, tint: (shown.firstIndex(of: use) ?? 0) + 1)
    }

    private func showTiles() {
        let disk = monitor.disk
        tiles[0].show(disk.map { "\(GB.storage($0.free)) free" } ?? "…", "Storage", disk.map { 1 - Double($0.free) / Double(max($0.total, 1)) } ?? 0, isBad: disk?.isLow == true)
        let busy = monitor.processor
        tiles[1].show(busy.map { "\(Int(($0 * 100).rounded()))% busy" } ?? "…", "Processor", busy ?? 0, isBad: (busy ?? 0) > 0.9)
        let servers = monitor.servers, old = forgotten.count
        tiles[2].show(servers.map { $0.isEmpty ? "None running" : "\($0.count) server\($0.count == 1 ? "" : "s")" } ?? "…",
                      servers?.isEmpty == true ? "Servers" : old > 0 ? "\(old) forgotten" : "None forgotten", Double(min(servers?.count ?? 0, 15)) / 15, isBad: old > 0)
        if tiles.count > 3 {
            let battery = monitor.battery
            tiles[3].show(battery.map { "\(Int(($0.level * 100).rounded()))%" } ?? "…", battery?.isPluggedIn == true ? "Battery, plugged in" : "Battery", battery?.level ?? 0, isBad: (battery?.level ?? 1) < 0.2 && battery?.isPluggedIn == false)
        }
    }

    private func appDetail(_ use: AppUse, tint: Int) {
        let count = use.processes.count
        let icon = { MacIcon(size: 21, bundle: use.bundles.first, symbol: "terminal.fill", tint: tint) }
        switch question {
        case let .force(asked):
            show(icon(), key: "force", use.name, "Quit it now? What isn't saved is lost.", [
                .init(title: "Cancel") { [weak self] in self?.ask(nil) },
                .init(title: "Force quit", isMain: true, run: sure { $0.quit(asked, byForce: true) }),
            ])
        case let .quit(asked):
            let some = asked.processes.count
            show(icon(), key: "quit", use.name, some == 1 ? "Stop it? What it's doing is lost." : "Stop these \(some)? What they're doing is lost.", [
                .init(title: "Cancel") { [weak self] in self?.ask(nil) },
                .init(title: some == 1 ? "Stop it" : "Stop \(some)", isMain: true, run: sure { $0.stop(tool: asked) }),
            ])
        default:
            let size = GB.memory(use.bytes) + (count > 1 ? " in \(count) parts" : "")
            if use.isApp {
                let isRunning = !MacMonitor.running(use).isEmpty
                show(icon(), key: "\(use.bytes / 50_000_000)-\(count)-\(isRunning)", use.name, size + (isRunning ? "" : ", in the background"), isRunning ? [
                    .init(title: "Force quit") { [weak self] in self?.ask(.force(use)) },
                    .init(title: "Quit", isMain: true) { [weak self] in self?.finish { $0.quit(use) } },
                ] : [])
            } else {
                // What apps started and what is meant to run always isn't stopped from here.
                let loose = use.loose, some = loose.processes.count
                show(icon(), key: "\(use.bytes / 50_000_000)-\(count)-\(some)", use.name, size + (some == 0 ? ", all used by apps or always on" : some < count ? ", \(count - some) used by apps or always on" : ""),
                     some == 0 ? [] : [.init(title: some == 1 && count > 1 ? "Stop the other…" : some < count ? "Stop the other \(some)…" : "Stop…", isMain: true) { [weak self] in self?.ask(.quit(loose)) }])
            }
        }
    }

    private func finish(_ run: (MacMonitor) -> Void) {
        run(monitor)
        picked = nil
        question = nil
        refresh()
    }

    private func storage() {
        mark.isHidden = true
        markText.isHidden = true
        let places = monitor.places.filter { ($0.bytes ?? 0) >= 500_000_000 || $0.id == picked }.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        let sum = places.reduce(0) { $0 + ($1.bytes ?? 0) }
        caption("Storage", monitor.disk.map { "\(GB.storage($0.free)) free of \(GB.storage($0.total))" } ?? "",
                monitor.isMeasuring ? "Measuring…" : places.isEmpty ? "Nothing large here" : "\(GB.storage(sum)) in \(places.count) places", isBad: monitor.disk?.isLow == true && !monitor.isMeasuring && !places.isEmpty)
        let chosen = places.first { $0.id == picked } ?? places.first
        bar.show(places.map { MacBlock(id: $0.id, name: $0.name, size: GB.storage($0.bytes ?? 0), bytes: max($0.bytes ?? 0, 1), symbol: $0.symbol, tint: monitor.places.firstIndex(of: $0) ?? 0) }, picked: chosen?.id)
        guard let place = chosen else { return show(nil, key: "") }
        let icon = MacIcon(size: 21, bundle: nil, symbol: place.symbol, tint: monitor.places.firstIndex(of: place) ?? 0)
        let isCleaning = monitor.cleaning == place.id, news = monitor.news[place.id]
        // Shows the place in Finder, one of its folders that is there.
        let reveal = MacDetail.Choice(title: "Show", isMain: place.cleaning == .show) { [weak self] in
            if let folder = place.folders.first(where: { FileManager.default.fileExists(atPath: $0.path) }) { self?.host?.reveal(folder) }
        }
        if case let .clean(asked) = question, asked.id == place.id {
            return show(icon, key: "clean", place.name, place.question, [
                .init(title: "Cancel") { [weak self] in self?.ask(nil) },
                .init(title: "Remove", isMain: true) { [weak self] in
                    guard let self, Date().timeIntervalSince(self.askedAt) > 0.6 else { return }
                    self.question = nil
                    self.monitor.clean(asked)
                },
            ])
        }
        let clean = MacDetail.Choice(title: "Clean up", isMain: true) { [weak self] in
            self?.picked = place.id
            self?.ask(.clean(place))
        }
        show(icon, key: "\(isCleaning)\(news ?? "")\(place.bytes ?? 0)\(monitor.cleaning ?? "")", place.name, isCleaning ? "Cleaning up…" : news ?? "\(GB.storage(place.bytes ?? 0)). \(place.about)",
             place.cleaning == .show || monitor.cleaning != nil ? [reveal] : [reveal, clean])
    }

    /// Made anew only when it says something else, so a button isn't swapped under the pointer.
    private func show(_ icon: MacIcon?, key: String, _ name: String = "", _ about: String = "", _ choices: [MacDetail.Choice] = []) {
        guard let icon else {
            detail?.removeFromSuperview()
            detail = nil
            detailKey = ""
            return
        }
        let whole = "\(page)|\(picked ?? "")|\(name)|\(key)"
        guard whole != detailKey else { return }
        detailKey = whole
        detail?.removeFromSuperview()
        let new = MacDetail(size: NSSize(width: inner, height: 36), icon: icon, title: name, text: about, choices: choices) { [weak self] in
            guard let self else { return }
            if self.page == .storage { self.go(.home) } else { self.pick(nil) }
        }
        new.setFrameOrigin(NSPoint(x: ShelfView.margin, y: Self.top + 54))
        addSubview(new)
        detail = new
    }

    // MARK: Servers

    private var forgotten: [LocalServer] {
        let now = Date()
        return (monitor.servers ?? []).filter { $0.isForgotten(now: now) }
    }

    private var serverCards: [ServerCard] { cards?.documentView?.subviews.compactMap { $0 as? ServerCard } ?? [] }

    private var isPointerOnCards: Bool {
        guard let window, let cards else { return false }
        return cards.bounds.contains(cards.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Made anew only when they say something else, so a press isn't lost to a new reading.
    private func showServerTools() {
        let old = forgotten.filter { monitor.stopping[$0.id] == nil }
        let key: String
        if case let .stop(list, byForce) = question { key = "ask\(byForce)" + list.map(\.id).joined() } else { key = "old\(old.map(\.id).joined())" }
        guard key != toolsKey else { return }
        toolsKey = key
        if case let .stop(list, byForce) = question {
            let what = list.count == 1 ? list[0].name : "these \(list.count)"
            return onTools([
                Pill("Cancel", fill: .clear, ink: ShelfStyle.quiet) { [weak self] in self?.ask(nil) },
                Pill(byForce ? "Force \(what) to stop" : "Yes, stop \(what)", fill: MacStyle.button, action: sure { $0.stop(list, byForce: byForce) }),
            ])
        }
        onTools([Pill("Back", symbol: "chevron.left", fill: .clear, ink: ShelfStyle.quiet) { [weak self] in self?.go(.home) }]
            + (old.isEmpty ? [] : [Pill("Stop \(old.count) forgotten…", fill: MacStyle.button) { [weak self] in self?.ask(.stop(old, byForce: false)) }]))
    }

    private func servers() {
        show(nil, key: "")
        [mark, markText].forEach { $0.isHidden = true }
        showServerTools()
        let list = monitor.servers ?? [], now = Date()
        // Under the pointer nothing moves; it only says what became of each.
        for card in serverCards { card.show(monitor, isMeant: question?.servers.map { $0.contains { $0.id == card.server.id } }) }
        let shown = list.map { "\($0.id)\($0.since(now: now))" } + ["\(monitor.servers == nil)"]
        guard cards == nil || shown != shownServers && !isPointerOnCards && question == nil else { return }
        shownServers = shown
        let at = cards?.contentView.bounds.origin ?? .zero
        cards?.removeFromSuperview()
        let step = ShelfCard.size.width + ShelfView.gap
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: max(bounds.width, ShelfView.margin * 2 + CGFloat(list.count) * step - ShelfView.gap), height: bounds.height))
        for (i, server) in list.enumerated() {
            let card = ServerCard(server, now: now) { [weak self] action in
                switch action {
                case .open: if let url = URL(string: "http://localhost:\(server.port)") { self?.host?.open(url) }
                case .stop: self?.ask(.stop([server], byForce: self?.monitor.ignores(server) == true))
                case .keep: self?.monitor.keep(server)
                }
            }
            card.host = host
            card.setFrameOrigin(NSPoint(x: ShelfView.margin + CGFloat(i) * step, y: ShelfView.room))
            card.show(monitor, isMeant: nil)
            document.addSubview(card)
        }
        if list.isEmpty {
            let label = ShelfStyle.label(12.5, ShelfStyle.quiet)
            label.stringValue = monitor.servers == nil ? "Looking for servers…" : "No servers are running"
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 42, width: bounds.width, height: 18)
            document.addSubview(label)
        }
        let scroll = RowScrollView(document)
        scroll.frame = bounds
        addSubview(scroll)
        scroll.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: NSPoint(x: min(at.x, max(0, document.frame.width - bounds.width)), y: 0))
        cards = scroll
    }

    func animateIn() {
        guard !Motion.isReduced else { return }
        for (i, tile) in tiles.enumerated() where !tile.isHidden { Motion.appear(tile.layer, delay: 0.08 + Double(i) * 0.03) }
        bar.layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.25, delay: 0.05), forKey: "appear")
    }
}

extension NSWorkspace {
    var hasBattery: Bool { MacReader.battery() != nil }
}

/// A short amber light right under the notch while memory is over its limit.
@MainActor
final class NotchLight {
    private let panel = BarPanel(level: .statusBar)

    init() { panel.ignoresMouseEvents = true }

    /// `notch`: where it ends at the bottom, or nil to put the light out.
    func show(under notch: NSRect?) {
        guard let notch else { return panel.orderOut(nil) }
        let size = NSSize(width: 64, height: 5)
        let frame = NSRect(x: (notch.midX - size.width / 2).rounded(), y: notch.minY - size.height, width: size.width, height: size.height)
        if panel.contentView?.layer?.sublayers?.isEmpty ?? true {
            let view = Self.view(size)
            panel.contentView = view
        }
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        panel.showOnActiveSpace()
    }

    func spaceChanged() { panel.spaceChanged() }

    static func view(_ size: NSSize) -> NSView {
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = 2.5
        view.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        let light = CALayer()
        light.frame = CGRect(x: 4, y: 1.5, width: size.width - 8, height: 2)
        light.cornerRadius = 1
        light.backgroundColor = MacStyle.warning.cgColor
        view.layer?.addSublayer(light)
        return view
    }
}

/// Memory ran out: which app takes the most, and a way to quit it.
final class MemoryWarning: NSView, ShelfContent {
    static let size = NSSize(width: 372, height: 60)
    private let icon: MacIcon
    override var isFlipped: Bool { true }

    init(_ use: AppUse, onLater: @escaping () -> Void, onQuit: @escaping () -> Void) {
        icon = MacIcon(size: 32, bundle: use.bundles.first, symbol: "terminal.fill", tint: 0)
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        icon.setFrameOrigin(NSPoint(x: 14, y: 13))
        let quit = Pill("Quit it", fill: MacStyle.button, action: onQuit), later = Pill("Not now", fill: .clear, ink: rgb(0xD2D7DE), action: onLater)
        quit.setFrameOrigin(NSPoint(x: Self.size.width - 13 - quit.frame.width, y: 17))
        later.setFrameOrigin(NSPoint(x: quit.frame.minX - 2 - later.frame.width, y: 17))
        let title = ShelfStyle.label(13, .white, .semibold), text = ShelfStyle.label(12, ShelfStyle.quiet, .medium)
        title.stringValue = "Memory is full"
        text.stringValue = "\(use.name) uses \(GB.memory(use.bytes))"
        title.frame = NSRect(x: 55, y: 12, width: later.frame.minX - 59, height: 17)
        text.frame = NSRect(x: 55, y: 29, width: later.frame.minX - 59, height: 16)
        [icon, title, text, later, quit].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    func animateIn() {
        icon.wantsLayer = true
        Motion.appear(icon.layer, delay: 0.06)
    }
}
