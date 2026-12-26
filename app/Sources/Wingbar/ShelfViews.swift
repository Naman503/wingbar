import AppKit
import ImageIO
import WingbarCore

/// Small previews, read off the main thread at the size they're drawn.
enum Thumbnail {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        // One or two at a time: decoding a full screenshot takes memory for a moment.
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// Big enough to fill `size`, whichever way round the picture is.
    static func make(_ url: URL, filling size: NSSize) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            var pixels = max(size.width, size.height) * 2
            if let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = about[kCGImagePropertyPixelWidth] as? CGFloat, let height = about[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0 {
                let scale = min(max(size.width * 2 / width, size.height * 2 / height), 1)
                pixels = min((max(width, height) * scale).rounded(.up), 1200)
            }
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(pixels),
            ] as CFDictionary)
            // A tall picture shows its top, where it's easiest to recognise.
            guard let image else { return nil }
            let shown = (CGFloat(image.width) * size.height / size.width).rounded()
            guard CGFloat(image.width) >= size.width, CGFloat(image.height) > shown else { return image }
            return image.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: shown)) ?? image
        }
    }

    static func load(_ url: URL, filling size: NSSize, done: @escaping @MainActor (CGImage?) -> Void) -> Operation {
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation] in
            guard operation?.isCancelled == false else { return }
            let image = make(url, filling: size)
            DispatchQueue.main.async { [weak operation] in
                guard operation?.isCancelled != true else { return }
                MainActor.assumeIsolated { done(image) }
            }
        }
        queue.addOperation(operation)
        return operation
    }
}

/// What a picture on the shelf can do.
@MainActor
protocol ShelfTileDelegate: AnyObject {
    func shelfCopy(_ shot: Screenshot) -> Bool
    func shelfMarkUp(_ shot: Screenshot)
    func shelfTrash(_ shot: Screenshot)
    func shelfDragMoved(to point: NSPoint)
    func shelfDragBegan()
    func shelfDragEnded(dropped: Bool)
}

/// What the notch opens onto; its parts arrive one after another.
@MainActor
protocol ShelfContent: NSView {
    func animateIn()
}

final class ShelfButton: NSButton {
    private var run: (() -> Void)?

    convenience init(symbol: String, label: String, size: CGFloat = 12, action: @escaping () -> Void) {
        self.init(frame: .zero)
        run = action
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = .white
        toolTip = label
        setAccessibilityLabel(label)
        target = self
        self.action = #selector(pressed)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func pressed() { run?() }
}

/// One screenshot: drag it out, click to copy, or use the buttons shown on hover.
final class ShelfTile: NSView, NSDraggingSource {
    static let pictureHeight: CGFloat = 94
    static let size = NSSize(width: 148, height: pictureHeight + 20)

    weak var delegate: ShelfTileDelegate?
    private(set) var shot: Screenshot?
    private let picture = NSView()
    private let caption = NSTextField(labelWithString: "")
    private let hasCaption: Bool
    var hasPicture: Bool { picture.layer?.contents != nil }
    private var buttons: NSView?
    private var loading: Operation?
    private var isPressed = false
    private var badge: NSView?
    private var pressedAt = NSPoint.zero
    private var note: Task<Void, Never>?

    init(hasCaption: Bool = true) {
        self.hasCaption = hasCaption
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size.width, height: hasCaption ? Self.size.height : Self.pictureHeight))
        wantsLayer = true
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 9
        picture.layer?.cornerCurve = .continuous
        picture.layer?.masksToBounds = true
        picture.layer?.contentsGravity = .resizeAspectFill
        picture.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        picture.layer?.borderWidth = 1
        picture.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        addSubview(picture)
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = NSColor(white: 1, alpha: 0.65)
        caption.alignment = .center
        caption.lineBreakMode = .byTruncatingTail
        caption.isHidden = !hasCaption
        addSubview(caption)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        picture.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.pictureHeight)
        caption.frame = NSRect(x: 0, y: Self.pictureHeight + 4, width: bounds.width, height: 15)
    }

    func show(_ shot: Screenshot, now: Date = Date()) {
        let isSame = self.shot == shot
        self.shot = shot
        note?.cancel()
        caption.stringValue = ScreenshotFolder.age(of: shot.taken, now: now)
        setAccessibilityLabel("Screenshot, \(caption.stringValue)")
        setAccessibilityHelp("Press to copy")
        toolTip = shot.url.lastPathComponent
        guard !isSame || picture.layer?.contents == nil else { return }
        clear()
        self.shot = shot
        loading = Thumbnail.load(shot.url, filling: NSSize(width: Self.size.width, height: Self.pictureHeight)) { [weak self] image in
            guard let self, self.shot == shot else { return }
            // A sliver (a slip of the mouse) is shown as it is, not blown up.
            let isSmall = image.map { CGFloat(min($0.width, $0.height)) < Self.pictureHeight } ?? false
            self.picture.layer?.contentsScale = 2
            self.picture.layer?.contentsGravity = isSmall ? .center : .resizeAspectFill
            self.picture.layer?.contents = image
        }
    }

    /// Drops the picture, so a tile out of sight holds nothing.
    func clear() {
        loading?.cancel()
        loading = nil
        shot = nil
        picture.layer?.contents = nil
        badge?.removeFromSuperview()
        badge = nil
        hideButtons()
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { showButtons() }
    override func mouseExited(with event: NSEvent) { hideButtons() }

    func showButtons() {
        guard buttons == nil, let shot else { return }
        // Above its neighbours while it's larger.
        layer?.zPosition = 1
        Motion.scale(picture.layer, to: 1.04)
        let bar = NSStackView(views: [
            ShelfButton(symbol: "doc.on.doc", label: "Copy") { [weak self] in self?.copyShot() },
            ShelfButton(symbol: "pencil.tip.crop.circle", label: "Mark up in Preview", size: 13) { [weak self] in self?.delegate?.shelfMarkUp(shot) },
            ShelfButton(symbol: "trash", label: "Move to Trash") { [weak self] in self?.delegate?.shelfTrash(shot) },
        ])
        bar.translatesAutoresizingMaskIntoConstraints = true
        bar.distribution = .fillEqually
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.86).cgColor
        bar.layer?.cornerRadius = 13
        picture.layer?.borderColor = NSColor.controlAccentColor.cgColor
        picture.layer?.borderWidth = 2
        bar.frame = NSRect(x: (bounds.width - 104) / 2, y: Self.pictureHeight - 32, width: 104, height: 26)
        addSubview(bar, positioned: .above, relativeTo: nil)
        buttons = bar
        Motion.appear(bar.layer, delay: 0)
    }

    private func hideButtons() {
        guard let bar = buttons else { return }
        bar.removeFromSuperview()
        buttons = nil
        layer?.zPosition = 0
        Motion.scale(picture.layer, to: 1)
        picture.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        picture.layer?.borderWidth = 1
    }

    // MARK: Click and drag

    /// The picture and caption are one target; only the buttons stand apart.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is ShelfButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        pressedAt = event.locationInWindow
        Motion.scale(picture.layer, to: 0.97, response: 0.2)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        Motion.scale(picture.layer, to: buttons == nil ? 1 : 1.04)
        copyShot()
    }

    override func mouseDragged(with event: NSEvent) {
        let moved = hypot(event.locationInWindow.x - pressedAt.x, event.locationInWindow.y - pressedAt.y)
        guard isPressed, moved > 4, let shot else { return }
        isPressed = false
        // The file itself: apps attach it, Finder copies it, and it stays in its folder.
        let item = NSDraggingItem(pasteboardWriter: shot.url as NSURL)
        let image = (picture.layer?.contents).map { NSImage(cgImage: $0 as! CGImage, size: .zero) }
        var size = picture.bounds.size
        if let image, image.size.width > 0 {
            let scale = min(size.width / image.size.width, size.height / image.size.height)
            size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        }
        let at = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height), contents: image)
        hideButtons()
        Motion.scale(picture.layer, to: 1)
        delegate?.shelfDragBegan()
        beginDraggingSession(with: [item], event: event, source: self)
    }

    /// Copy only, so dropping it in a folder never moves it out of this one.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) { delegate?.shelfDragMoved(to: screenPoint) }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        delegate?.shelfDragEnded(dropped: operation != [])
    }

    /// A round mark that pops up in the middle of the picture, then fades.
    private func flash(_ symbol: String, _ color: NSColor) {
        badge?.removeFromSuperview()
        let mark = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 17, weight: .bold))!)
        mark.contentTintColor = .white
        mark.frame = NSRect(x: (bounds.width - 38) / 2, y: (Self.pictureHeight - 38) / 2 - (buttons == nil ? 0 : 10), width: 38, height: 38)
        mark.wantsLayer = true
        mark.layer?.backgroundColor = color.cgColor
        mark.layer?.cornerRadius = 19
        addSubview(mark)
        badge = mark
        Motion.appear(mark.layer, delay: 0)
        Task { [weak self, weak mark] in
            try? await Task.sleep(for: .seconds(0.9))
            guard let mark else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                mark.animator().alphaValue = 0
            }
            mark.removeFromSuperview()
            if self?.badge === mark { self?.badge = nil }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        copyShot()
        return true
    }

    private func copyShot() {
        guard let shot, let delegate else { return }
        let isCopied = delegate.shelfCopy(shot)
        let text = isCopied ? "Copied" : "Couldn't copy"
        flash(isCopied ? "checkmark" : "xmark", isCopied ? .systemGreen : .systemRed)
        guard hasCaption else { return }
        note?.cancel()
        caption.stringValue = text
        caption.textColor = .white
        note = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard let self else { return }
            self.caption.textColor = NSColor(white: 1, alpha: 0.65)
            guard !Task.isCancelled, let shot = self.shot else { return }
            self.caption.stringValue = ScreenshotFolder.age(of: shot.taken, now: Date())
        }
    }
}

extension ShelfTile {
    func animateIn(delay: Double) { Motion.appear(layer, delay: delay) }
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

/// A row that also scrolls with an ordinary mouse wheel.
final class RowScrollView: NSScrollView {
    /// The collection view turns its scroll bar back on; the faded ends say enough.
    override var hasHorizontalScroller: Bool { get { false } set {} }

    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let document = documentView else { return super.scrollWheel(with: event) }
        let step = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
        let most = max(0, document.frame.width - contentView.bounds.width)
        contentView.scroll(to: NSPoint(x: min(max(contentView.bounds.minX - step, 0), most), y: contentView.bounds.minY))
        reflectScrolledClipView(contentView)
    }
}

/// The open shelf: a row of screenshots, newest first, on black like the notch.
final class ShelfView: NSView, NSCollectionViewDataSource, ShelfContent {
    private let title = NSTextField(labelWithString: "Screenshots")
    private let hint = NSTextField(labelWithString: "")
    private let row = NSCollectionView()
    private let scroll = RowScrollView()
    private var pin: ShelfButton!
    private var folder: ShelfButton!
    private(set) var shots: [Screenshot]
    private weak var delegate: ShelfTileDelegate?

    static let margin: CGFloat = 18, gap: CGFloat = 12
    /// Room above and below the row for a picture that grows under the pointer.
    static let room: CGFloat = 6
    private let fade = CAGradientLayer()

    static func size(for count: Int, in width: CGFloat) -> NSSize {
        let tiles = CGFloat(min(max(count, 2), 5))
        let wanted = tiles * ShelfTile.size.width + (tiles - 1) * gap + margin * 2
        return NSSize(width: min(wanted, width - 24), height: 12 + 18 + 10 + ShelfTile.size.height + 8 + 15 + 12)
    }

    init(shots: [Screenshot], size: NSSize, isPinned: Bool, delegate: ShelfTileDelegate, onPin: @escaping () -> Void, onFolder: @escaping () -> Void) {
        self.shots = shots
        self.delegate = delegate
        super.init(frame: NSRect(origin: .zero, size: size))
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = .white
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = NSColor(white: 1, alpha: 0.6)
        hint.alignment = .center
        pin = ShelfButton(symbol: "pin", label: "Keep open", size: 13, action: onPin)
        folder = ShelfButton(symbol: "folder", label: "Open the folder", size: 13, action: onFolder)

        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = ShelfTile.size
        layout.minimumLineSpacing = Self.gap
        layout.sectionInset = NSEdgeInsets(top: Self.room, left: Self.margin, bottom: Self.room, right: Self.margin)
        row.collectionViewLayout = layout
        row.register(ShelfItem.self, forItemWithIdentifier: ShelfItem.id)
        row.backgroundColors = [.clear]
        row.dataSource = self
        scroll.documentView = row
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        // Pictures fade at both ends instead of being cut off.
        fade.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        scroll.wantsLayer = true
        scroll.layer?.mask = fade
        [title, pin, folder, scroll, hint].forEach(addSubview)
        setPinned(isPinned)
        updateHint()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = bounds.width
        title.frame = NSRect(x: Self.margin, y: 12, width: 200, height: 18)
        folder.frame = NSRect(x: width - Self.margin - 22, y: 10, width: 22, height: 22)
        pin.frame = NSRect(x: width - Self.margin - 52, y: 10, width: 22, height: 22)
        scroll.frame = NSRect(x: 0, y: 40 - Self.room, width: width, height: ShelfTile.size.height + Self.room * 2)
        fade.frame = scroll.bounds
        let soft = Self.margin / max(width, 1)
        fade.locations = [0, soft, 1 - soft, 1].map { NSNumber(value: Double($0)) }
        hint.frame = NSRect(x: Self.margin, y: 40 + ShelfTile.size.height + 8, width: width - Self.margin * 2, height: 15)
    }

    func setPinned(_ on: Bool) {
        pin.image = NSImage(systemSymbolName: on ? "pin.fill" : "pin", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        pin.contentTintColor = on ? .controlAccentColor : .white
        let label = on ? "Kept open. Click to let it close" : "Keep open"
        pin.toolTip = label
        pin.setAccessibilityLabel(label)
    }

    func animateIn() {
        layoutSubtreeIfNeeded()
        for (i, view) in [title, pin, folder].enumerated() {
            view?.wantsLayer = true
            view?.layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.2, delay: 0.06 + Double(i) * 0.02), forKey: "appear")
        }
        hint.wantsLayer = true
        hint.layer?.add(Motion.ease("opacity", from: 0, to: 1, duration: 0.25, delay: 0.2), forKey: "appear")
        let tiles = row.visibleItems().compactMap { ($0 as? ShelfItem)?.tile }.sorted { $0.frame.minX < $1.frame.minX }
        for (i, tile) in tiles.prefix(7).enumerated() { tile.animateIn(delay: 0.05 + Double(i) * 0.03) }
    }

    /// New ones slide in and removed ones make room.
    func update(_ new: [Screenshot]) {
        guard new != shots else { return }
        let change = new.difference(from: shots)
        shots = new
        updateHint()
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

    private func updateHint() {
        hint.stringValue = shots.isEmpty ? "Take one with ⌘⇧4 and it waits here"
            : shots.count > 5 ? "Drag one anywhere, or click to copy. Scroll for older ones."
            : "Drag one anywhere, or click to copy."
    }

    func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { shots.count }

    func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = view.makeItem(withIdentifier: ShelfItem.id, for: path)
        if let tile = (item as? ShelfItem)?.tile, shots.indices.contains(path.item) {
            tile.delegate = delegate
            tile.show(shots[path.item])
        }
        return item
    }
}

/// Shown for a few seconds after a screenshot: the picture, and what became of it.
final class PeekView: NSView, ShelfContent {
    static let size = NSSize(width: 268, height: ShelfTile.pictureHeight + 24)
    private let tile = ShelfTile(hasCaption: false)
    private let lines: NSStackView

    init(shot: Screenshot, isCopied: Bool, delegate: ShelfTileDelegate) {
        lines = NSStackView(views: ["Saved"].map(Self.line) + (isCopied ? ["Copied"].map(Self.line) : []))
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 6
        tile.delegate = delegate
        tile.show(shot)
        addSubview(tile)
        addSubview(lines)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        tile.frame = NSRect(x: 12, y: 12, width: ShelfTile.size.width, height: ShelfTile.pictureHeight)
        let size = lines.fittingSize
        lines.frame = NSRect(x: 12 + ShelfTile.size.width + 14, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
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
        let mark = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!)
        mark.contentTintColor = .systemGreen
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .white
        let line = NSStackView(views: [mark, label])
        line.spacing = 6
        return line
    }
}
