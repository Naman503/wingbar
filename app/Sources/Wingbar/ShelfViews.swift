import AppKit
import WingbarCore

enum ShelfTab: String, CaseIterable {
    case shots, downloads, texts, parked, mac

    var title: String { ["Screenshots", "Downloads", "Text", "Parked", "Mac"][Self.allCases.firstIndex(of: self)!] }
    var symbol: String { ["photo.on.rectangle", "arrow.down.circle", "text.alignleft", "tray", "waveform.path.ecg"][Self.allCases.firstIndex(of: self)!] }
}

struct ShelfContents {
    enum Downloads: Equatable { case loading, refused, files([DownloadedFile]) }
    var shots: [Screenshot] = []
    var downloads = Downloads.loading
    var texts: [CopiedText] = []
    var isTextRefused = false
    var parked: [ParkedFile] = []
}

/// What the notch opens onto; its parts arrive one after another.
@MainActor
protocol ShelfContent: NSView {
    func animateIn()
}

/// A row that also scrolls with an ordinary mouse wheel, fading at both ends.
final class RowScrollView: NSScrollView {
    private let fade = CAGradientLayer()

    init(_ document: NSView) {
        super.init(frame: .zero)
        documentView = document
        drawsBackground = false
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        fade.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        wantsLayer = true
        layer?.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The collection view turns its scroll bar back on; the faded ends say enough.
    override var hasHorizontalScroller: Bool { get { false } set {} }

    override func layout() {
        super.layout()
        guard fade.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let soft = ShelfView.margin / max(bounds.width, 1)
        fade.locations = [0, soft, 1 - soft, 1].map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }

    private var most: CGFloat { max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width) }
    /// Where a mouse wheel's last step is taking it.
    private var goal: (x: CGFloat, until: Date)?

    /// Where it's scrolled to, kept when its cards are made anew.
    var offset: CGFloat {
        get { contentView.bounds.minX }
        set {
            contentView.scroll(to: NSPoint(x: min(max(newValue, 0), most), y: contentView.bounds.minY))
            reflectScrolledClipView(contentView)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return super.scrollWheel(with: event) }
        if event.hasPreciseScrollingDeltas || Motion.isReduced {
            goal = nil
            offset -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
            return
        }
        // A wheel moves in jumps: glide there, each step going on from where the last one leads.
        let from = goal.flatMap { $0.until > Date() ? $0.x : nil } ?? offset
        let x = min(max(from - event.scrollingDeltaY * 40, 0), most)
        goal = (x, Date().addingTimeInterval(0.22))
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            contentView.animator().setBoundsOrigin(NSPoint(x: x, y: contentView.bounds.minY))
        }
        reflectScrolledClipView(contentView)
    }
}

private final class Flipped: NSView {
    override var isFlipped: Bool { true }
}

/// A row of possibly hundreds of cards, of which only those in sight exist.
final class LongRow: NSView {
    private let count: Int
    private let make: (Int) -> NSView
    private var cards: [Int: NSView] = [:]
    override var isFlipped: Bool { true }

    init(count: Int, height: CGFloat, make: @escaping (Int) -> NSView) {
        self.count = count
        self.make = make
        super.init(frame: NSRect(x: 0, y: 0, width: ShelfView.margin * 2 + CGFloat(count) * Self.step - ShelfView.gap, height: height))
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    private static let step = ShelfCard.size.width + ShelfView.gap

    func follow(_ scroll: NSScrollView) {
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fill), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        fill()
    }

    @objc private func fill() {
        guard let clip = superview as? NSClipView, count > 0 else { return }
        // Two more on each side, so none is made in the middle of being looked at.
        let width = max(clip.bounds.width, enclosingScrollView?.frame.width ?? 0)
        let first = max(0, min(count - 1, Int((clip.bounds.minX - ShelfView.margin) / Self.step) - 2))
        let last = min(count - 1, Int((clip.bounds.minX + width) / Self.step) + 2)
        let wanted = first...max(first, last)
        for (i, card) in cards where !wanted.contains(i) {
            card.removeFromSuperview()
            cards[i] = nil
        }
        for i in wanted where cards[i] == nil {
            let card = make(i)
            card.setFrameOrigin(NSPoint(x: ShelfView.margin + CGFloat(i) * Self.step, y: ShelfView.room))
            addSubview(card)
            cards[i] = card
        }
    }
}

/// The open shelf: its tabs, and a row of cards for the chosen one.
final class ShelfView: NSView, NSCollectionViewDataSource, ShelfContent {
    static let margin: CGFloat = 14, gap: CGFloat = 8
    /// Room around the row for a picture that grows under the pointer.
    static let room: CGFloat = 7
    static let bodyTop: CGFloat = 8 + Pill.height + 8 - room, bodyHeight = ShelfCard.size.height + room * 2

    static func size(in width: CGFloat) -> NSSize { NSSize(width: min(660, width - 24), height: bodyTop + bodyHeight - room + 14) }

    private(set) var tab: ShelfTab
    private(set) var contents: ShelfContents
    private(set) var picked: [Screenshot] = []
    private weak var host: ShelfHost?
    private let onTab: (ShelfTab) -> Void
    private let onSettings: (ShelfTab) -> Void
    private var tabs: [(ShelfTab, Pill)] = []
    private let pin: ShelfButton
    private let folder: ShelfButton
    private var body = NSView()
    private var row: NSCollectionView?
    private var zone: ParkingZone?
    private let monitor: MacMonitor
    private(set) var mac: MacView?
    /// What the Mac tab puts beside the pin.
    private var macTools: [Pill] = []
    /// What to do with the picked ones, beside the pin.
    private var picks: [Pill] = []
    private var clear: ShelfButton!

    init(_ contents: ShelfContents, tab: ShelfTab, tabs shown: [ShelfTab], size: NSSize, isPinned: Bool, host: ShelfHost, monitor: MacMonitor,
         onTab: @escaping (ShelfTab) -> Void, onPin: @escaping () -> Void, onFolder: @escaping () -> Void, onSettings: @escaping (ShelfTab) -> Void) {
        self.contents = contents
        self.tab = tab
        self.host = host
        self.onTab = onTab
        self.onSettings = onSettings
        self.monitor = monitor
        pin = ShelfButton(symbol: "pin", label: "Keep open", size: 13, color: ShelfStyle.quiet, action: onPin)
        folder = ShelfButton(symbol: "folder", label: "Open the folder", size: 13, color: ShelfStyle.quiet, action: onFolder)
        super.init(frame: NSRect(origin: .zero, size: size))
        for item in shown {
            let pill = Pill(item.title, symbol: item.symbol, fill: .clear) { [weak self] in self?.choose(item) }
            pill.toolTip = item.title
            tabs.append((item, pill))
            addSubview(pill)
        }
        clear = ShelfButton(symbol: "trash", label: "Clear the list", size: 12.5, color: ShelfStyle.quiet) { [weak self] in
            guard let self else { return }
            if self.tab == .texts { self.host?.forgetTexts() } else { self.host?.unpark(self.contents.parked) }
        }
        let last = NSRect(x: size.width - Self.margin - 24, y: 8, width: 26, height: 26)
        folder.frame = last
        clear.frame = last
        pin.frame = last.offsetBy(dx: -28, dy: 0)
        [pin, folder, clear].forEach { addSubview($0!) }
        setPinned(isPinned)
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func setPinned(_ on: Bool) {
        pin.set(symbol: on ? "pin.fill" : "pin", label: on ? "Kept open. Click to let it close" : "Keep open", size: 13)
        pin.contentTintColor = on ? ShelfStyle.accent : ShelfStyle.quiet
    }

    // MARK: Tabs

    func choose(_ new: ShelfTab) {
        guard new != tab else { return }
        let forward = ShelfTab.allCases.firstIndex(of: new)! > ShelfTab.allCases.firstIndex(of: tab)!
        tab = new
        picked = []
        onTab(new)
        rebuild()
        guard !Motion.isReduced else { return }
        body.wantsLayer = true
        body.layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.18), forKey: "appear")
        body.layer?.add(Motion.spring("transform.translation.x", from: forward ? 22 : -22, to: 0, response: 0.3, damping: 0.9), forKey: "slide")
    }

    /// Only the chosen tab shows its name; the others make room for it.
    private func placeTabs(animated: Bool) {
        var left = Self.margin - 4
        for (item, pill) in tabs {
            pill.isWide = item == tab
            pill.fill = item == tab ? ShelfStyle.selected : .clear
            pill.ink = item == tab ? .white : ShelfStyle.quiet
            pill.setAccessibilitySelected(item == tab)
            let frame = NSRect(x: left, y: 8, width: pill.width, height: Pill.height)
            left += frame.width + 2
            if animated { Motion.move(pill, to: frame) } else { pill.frame = frame }
        }
    }

    /// The tab the row was made for, and its cards, used again when only a few changed.
    private var builtTab: ShelfTab?
    private var fileCards: [URL: FileCard] = [:]

    private func fileCard(_ url: URL, _ details: String, ending: [(String, String, () -> Void)]) -> FileCard {
        if let card = fileCards[url] {
            card.say(details)
            return card
        }
        return FileCard(url, details: details, host: host, ending: ending)
    }

    private func rebuild() {
        let isSame = builtTab == tab
        builtTab = tab
        let offset = isSame ? (body as? RowScrollView)?.offset ?? 0 : 0
        if !isSame { fileCards = [:] }
        defer {
            let shown = (body as? RowScrollView)?.documentView?.subviews ?? []
            fileCards = Dictionary(shown.compactMap { $0 as? FileCard }.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
            if offset > 0, let row = body as? RowScrollView {
                row.layoutSubtreeIfNeeded()
                row.offset = offset
            }
        }
        placeTabs(animated: window != nil)
        folder.isHidden = tab == .texts || tab == .parked || tab == .mac
        pin.setFrameOrigin(NSPoint(x: bounds.width - Self.margin - (tab == .mac ? 24 : 52), y: 8))
        showMacTools([])
        mac = nil
        clear.isHidden = !(tab == .texts && !contents.texts.isEmpty || tab == .parked && !contents.parked.isEmpty)
        body.removeFromSuperview()
        row = nil
        zone = nil
        switch tab {
        case .shots: body = contents.shots.isEmpty ? empty("Take a screenshot with ⌘⇧4 and it waits here") : shotsRow()
        case .downloads:
            switch contents.downloads {
            case .loading: body = empty("")
            case .refused: body = empty("macOS keeps your Downloads folder closed to Wingbar", button: "Open System Settings")
            case let .files(files):
                body = files.isEmpty ? empty("Nothing in Downloads") : cards(files.map { file in
                    fileCard(file.url, file.details(now: Date()), ending: [
                        ("folder", "Show in Finder", { [weak self] in self?.host?.reveal(file.url) }),
                        ("arrow.up.forward", "Open", { [weak self] in self?.host?.open(file.url) }),
                    ])
                })
            }
        case .texts:
            body = contents.isTextRefused ? empty("macOS keeps copied text from Wingbar", button: "Open System Settings")
                : contents.texts.isEmpty ? empty("Text you copy waits here for 7 days")
                : textRow(contents.texts)
        case .parked:
            let zone = ParkingZone()
            self.zone = zone
            body = cards([zone] + contents.parked.map { file in
                fileCard(file.url, file.url.deletingLastPathComponent().lastPathComponent, ending: [
                    ("xmark", "Stop keeping it here", { [weak self] in self?.host?.unpark([file]) }),
                    ("folder", "Show in Finder", { [weak self] in self?.host?.reveal(file.url) }),
                ])
            })
        case .mac:
            let view = MacView(frame: bodyFrame, monitor: monitor, host: host, onTools: { [weak self] in self?.showMacTools($0) }, onPage: {})
            mac = view
            body = view
        }
        addSubview(body)
        refreshPicks()
    }

    private func showMacTools(_ tools: [Pill]) {
        macTools.forEach { $0.removeFromSuperview() }
        macTools = tools
        var right = pin.frame.minX - 4
        for pill in tools.reversed() {
            right -= pill.frame.width
            pill.setFrameOrigin(NSPoint(x: right, y: 8))
            right -= 4
            addSubview(pill)
        }
    }

    private var bodyFrame: NSRect { NSRect(x: 0, y: Self.bodyTop, width: bounds.width, height: Self.bodyHeight) }

    private func empty(_ text: String, button: String? = nil) -> NSView {
        let view = Flipped(frame: bodyFrame)
        let label = ShelfStyle.label(12.5, ShelfStyle.quiet)
        label.stringValue = text
        label.alignment = .center
        label.frame = NSRect(x: Self.margin, y: button == nil ? 42 : 24, width: bounds.width - Self.margin * 2, height: 18)
        view.addSubview(label)
        if let button {
            let pill = Pill(button, fill: ShelfStyle.accent) { [weak self] in self.map { $0.onSettings($0.tab) } }
            pill.setFrameOrigin(NSPoint(x: (bounds.width - pill.frame.width) / 2, y: 52))
            view.addSubview(pill)
        }
        return view
    }

    private func cards(_ cards: [NSView]) -> NSView {
        let step = ShelfCard.size.width + Self.gap
        let document = Flipped(frame: NSRect(x: 0, y: 0, width: Self.margin * 2 + CGFloat(cards.count) * step - Self.gap, height: Self.bodyHeight))
        for (i, card) in cards.enumerated() {
            card.setFrameOrigin(NSPoint(x: Self.margin + CGFloat(i) * step, y: Self.room))
            document.addSubview(card)
        }
        let scroll = RowScrollView(document)
        scroll.frame = bodyFrame
        return scroll
    }

    private func textRow(_ texts: [CopiedText]) -> NSView {
        let row = LongRow(count: texts.count, height: Self.bodyHeight) { [weak self] in TextCard(texts[$0], host: self?.host) }
        let scroll = RowScrollView(row)
        scroll.frame = bodyFrame
        row.follow(scroll)
        return scroll
    }

    /// Something that can be parked is held over the shelf.
    func setDropping(_ on: Bool) { zone?.isLit = on }

    // MARK: Screenshots

    private func shotsRow() -> NSView {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = ShelfCard.size
        layout.minimumLineSpacing = Self.gap
        layout.sectionInset = NSEdgeInsets(top: Self.room, left: Self.margin, bottom: Self.room, right: Self.margin)
        let row = NSCollectionView()
        row.collectionViewLayout = layout
        row.register(ShelfItem.self, forItemWithIdentifier: ShelfItem.id)
        row.backgroundColors = [.clear]
        row.dataSource = self
        self.row = row
        let scroll = RowScrollView(row)
        scroll.frame = bodyFrame
        return scroll
    }

    private var tiles: [ShelfTile] { row?.visibleItems().compactMap { ($0 as? ShelfItem)?.tile }.sorted { $0.frame.minX < $1.frame.minX } ?? [] }

    func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { contents.shots.count }

    func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = view.makeItem(withIdentifier: ShelfItem.id, for: path)
        if let tile = (item as? ShelfItem)?.tile, contents.shots.indices.contains(path.item) {
            tile.host = host
            tile.onPick = { [weak self] in self?.pick($0) }
            tile.together = { [weak self] in self?.together(with: $0) ?? [] }
            tile.show(contents.shots[path.item])
            tile.isPicked = picked.contains(contents.shots[path.item])
        }
        return item
    }

    func pick(_ shot: Screenshot) {
        if let index = picked.firstIndex(of: shot) { picked.remove(at: index) } else { picked.append(shot) }
        for tile in tiles { tile.isPicked = tile.shot.map(picked.contains) ?? false }
        refreshPicks()
    }

    /// Dragging a picked one takes all of them; another goes alone.
    private func together(with shot: Screenshot) -> [ShelfCell.Dragged] {
        let shown = tiles
        return (picked.contains(shot) ? picked : [shot]).compactMap { one in
            (shown.first { $0.shot == one } ?? shown.first)?.dragged(one)
        }
    }

    // MARK: Updates

    func update(_ new: ShelfContents) {
        let old = contents
        contents = new
        switch tab {
        case .shots:
            guard new.shots != old.shots else { return }
            picked.removeAll { !new.shots.contains($0) }
            guard let row, !new.shots.isEmpty else { return rebuild() }
            slide(row, from: old.shots, to: new.shots)
            refreshPicks()
        case .downloads: if new.downloads != old.downloads { rebuild() }
        case .texts: if new.texts != old.texts || new.isTextRefused != old.isTextRefused { rebuild() }
        case .parked: if new.parked != old.parked { rebuild() }
        case .mac: mac?.refresh()
        }
    }

    /// New ones slide in and removed ones make room.
    private func slide(_ row: NSCollectionView, from old: [Screenshot], to new: [Screenshot]) {
        let change = new.difference(from: old)
        guard change.count <= 6, !Motion.isReduced else { return row.reloadData() }
        var added = Set<IndexPath>(), removed = Set<IndexPath>()
        for step in change {
            switch step {
            case let .insert(offset, _, _): added.insert(IndexPath(item: offset, section: 0))
            case let .remove(offset, _, _): removed.insert(IndexPath(item: offset, section: 0))
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            row.animator().performBatchUpdates {
                row.deleteItems(at: removed)
                row.insertItems(at: added)
            }
        }
    }

    // MARK: Picked ones

    private func refreshPicks() {
        let wasEmpty = picks.isEmpty
        picks.forEach { $0.removeFromSuperview() }
        picks = []
        guard !picked.isEmpty else { return }
        let drag = Pill(picked.count == 1 ? "1 picked" : "Drag \(picked.count)", symbol: "square.stack.3d.up.fill", fill: ShelfStyle.accent)
        drag.toolTip = "Drag this to take all picked ones"
        drag.host = host
        drag.things = { [weak self] in self.flatMap { shelf in shelf.picked.first.map { shelf.together(with: $0) } } ?? [] }
        let copy = Pill("Copy", fill: ShelfStyle.selected) { [weak self] in
            guard let self, self.host?.copyFiles(self.picked.map(\.url)) ?? false else { return }
            self.clearPicks()
        }
        picks = [drag, copy, Pill("Clear", fill: .clear, ink: ShelfStyle.quiet) { [weak self] in self?.clearPicks() }]
        var right = pin.frame.minX - 4
        for pill in picks.reversed() {
            right -= pill.frame.width
            pill.setFrameOrigin(NSPoint(x: right, y: 8))
            right -= 4
            addSubview(pill)
            if wasEmpty { Motion.appear(pill.layer, delay: 0) }
        }
    }

    private func clearPicks() {
        picked = []
        tiles.forEach { $0.isPicked = false }
        refreshPicks()
    }

    func animateIn() {
        layoutSubtreeIfNeeded()
        for (i, view) in (tabs.map { $0.1 as NSView } + [pin, folder, clear!]).enumerated() {
            view.wantsLayer = true
            view.layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.2, delay: 0.05 + Double(i) * 0.02), forKey: "appear")
        }
        if let mac { return mac.animateIn() }
        let shown = row == nil ? (body as? NSScrollView)?.documentView?.subviews ?? [body] : tiles
        for (i, card) in shown.prefix(6).enumerated() {
            card.wantsLayer = true
            Motion.appear(card.layer, delay: 0.05 + Double(i) * 0.03)
        }
    }
}

final class ShelfItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("shot")
    var tile: ShelfTile { view as! ShelfTile }
    override func loadView() { view = ShelfTile() }
    override func prepareForReuse() {
        super.prepareForReuse()
        tile.clear()
    }
}

/// Shown for a few seconds after a screenshot: the picture, and what became of it.
final class PeekView: NSView, ShelfContent {
    static let size = NSSize(width: 250, height: ShelfCard.size.height + 22)
    private let tile = ShelfTile(hasDetails: false)
    private let lines: NSStackView

    init(shot: Screenshot, isCopied: Bool, host: ShelfHost) {
        lines = NSStackView(views: ["Saved"].map(Self.line) + (isCopied ? ["Copied"].map(Self.line) : []))
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 6
        tile.host = host
        tile.show(shot)
        addSubview(tile)
        addSubview(lines)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        tile.frame = NSRect(origin: NSPoint(x: 11, y: 11), size: ShelfCard.size)
        let size = lines.fittingSize
        lines.frame = NSRect(x: 11 + ShelfCard.size.width + 13, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    func animateIn() {
        layoutSubtreeIfNeeded()
        tile.animateIn(delay: 0.05)
        // "Saved", then "Copied", each with its own tick.
        for (i, line) in lines.arrangedSubviews.enumerated() {
            line.wantsLayer = true
            Motion.appear(line.layer, delay: 0.16 + Double(i) * 0.09)
        }
    }

    private static func line(_ text: String) -> NSView {
        let mark = NSImageView(image: ShelfStyle.symbol("checkmark.circle.fill", 12)!)
        mark.contentTintColor = .systemGreen
        let label = ShelfStyle.label(12.5, .white, .medium)
        label.stringValue = text
        let line = NSStackView(views: [mark, label])
        line.spacing = 6
        return line
    }
}

/// The picture under the pointer, large, below the shelf. It never takes a click.
@MainActor
final class ShelfPreview {
    /// A new one each time it appears, like the shelf's.
    private(set) var panel = ShelfPreview.newPanel()
    private var pending: Task<Void, Never>?
    private(set) var shot: Screenshot?

    private static func newPanel() -> BarPanel {
        let panel = BarPanel(level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)
        return panel
    }

    /// `below`: the shelf's frame. Once one shows, the next follows quickly.
    func rest(on new: Screenshot?, below shelf: NSRect, screen: NSRect) {
        pending?.cancel()
        guard new != shot else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(new == nil ? 0.12 : self?.shot == nil ? 0.55 : 0.1))
            guard !Task.isCancelled, let self else { return }
            guard let new else { return self.hide() }
            let room = NSSize(width: min(900, screen.width - 80), height: shelf.minY - max(screen.minY, screen.maxY - 1400) - 50)
            let image: CGImage?
            if new.isRecording {
                image = await withCheckedContinuation { done in Thumbnail.icon(new.url, size: room) { done.resume(returning: $0) } }
            } else {
                image = await Task.detached(priority: .userInitiated) { Thumbnail.whole(new.url, fitting: room) }.value
            }
            guard !Task.isCancelled, let image else { return }
            // One that's as small as its tile already shows whole.
            guard CGFloat(image.width) > ShelfCard.size.width * 2 || CGFloat(image.height) > ShelfCard.size.height * 2 else { return self.hide() }
            self.show(image, of: new, below: shelf)
        }
    }

    private func show(_ image: CGImage, of new: Screenshot, below shelf: NSRect) {
        let isFirst = shot == nil, edge: CGFloat = 7
        shot = new
        let size = NSSize(width: CGFloat(image.width) / 2 + edge * 2, height: CGFloat(image.height) / 2 + edge * 2)
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = 14
        view.layer?.cornerCurve = .continuous
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        let picture = CALayer()
        picture.frame = view.bounds.insetBy(dx: edge, dy: edge)
        picture.contents = image
        picture.cornerRadius = 8
        picture.masksToBounds = true
        view.layer?.addSublayer(picture)
        let holder = NSView(frame: view.bounds)
        holder.wantsLayer = true
        holder.addSubview(view)
        if isFirst {
            panel.orderOut(nil)
            panel = Self.newPanel()
        }
        panel.contentView = holder
        panel.setFrame(NSRect(x: (shelf.midX - size.width / 2).rounded(), y: shelf.minY - 10 - size.height, width: size.width, height: size.height), display: true)
        panel.alphaValue = 1
        panel.spaceChanged()
        panel.showOnActiveSpace()
        if isFirst { Motion.appear(view.layer, delay: 0) }
    }

    func hide() {
        pending?.cancel()
        guard shot != nil else { return }
        shot = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }
}
