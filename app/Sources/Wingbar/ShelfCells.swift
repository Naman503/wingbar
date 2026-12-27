import AppKit
import WingbarCore

/// What the things on the shelf ask for.
@MainActor
protocol ShelfHost: AnyObject {
    func copy(_ shot: Screenshot) -> Bool
    func markUp(_ shot: Screenshot)
    func trash(_ shot: Screenshot)
    func readText(in shot: Screenshot, done: @escaping @MainActor (Bool) -> Void)
    func hideDetails(in shot: Screenshot)
    /// The pointer rests on this picture, or on none.
    func rest(on shot: Screenshot?)
    func open(_ url: URL)
    func reveal(_ url: URL)
    func copyFiles(_ urls: [URL]) -> Bool
    func copyText(_ text: String)
    func forget(_ text: String)
    func forgetTexts()
    func unpark(_ files: [ParkedFile])
    func dragBegan()
    func dragMoved(to point: NSPoint)
    func dragEnded(dropped: Bool)
}

enum ShelfStyle {
    static let card = NSColor(red: 0.086, green: 0.094, blue: 0.11, alpha: 1)
    static let selected = NSColor(red: 0.145, green: 0.157, blue: 0.18, alpha: 1)
    static let quiet = NSColor(red: 0.64, green: 0.67, blue: 0.71, alpha: 1)
    static let glass = NSColor(red: 0.07, green: 0.078, blue: 0.098, alpha: 0.88)
    static let accent = NSColor(red: 0.18, green: 0.5, blue: 0.94, alpha: 1)

    static func symbol(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    static func label(_ size: CGFloat, _ color: NSColor, _ weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }
}

final class ShelfButton: NSButton {
    private var run: (() -> Void)?

    convenience init(symbol: String, label: String, size: CGFloat = 12, color: NSColor = .white, action: @escaping () -> Void) {
        self.init(frame: .zero)
        run = action
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = color
        set(symbol: symbol, label: label, size: size)
        target = self
        self.action = #selector(pressed)
    }

    func set(symbol: String, label: String, size: CGFloat = 12) {
        image = ShelfStyle.symbol(symbol, size)
        toolTip = label
        setAccessibilityLabel(label)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func pressed() { run?() }
}

/// Anything on the shelf: click it, or drag it out.
class ShelfCell: NSView, NSDraggingSource {
    weak var host: ShelfHost?
    private(set) var isHovered = false
    private(set) var isPressed = false { didSet { if isPressed != oldValue { pressChanged() } } }
    private var pressedAt = NSPoint.zero

    struct Dragged {
        var writer: NSPasteboardWriting
        var image: NSImage?
        var size: NSSize
    }

    func dragged() -> [Dragged] { [] }
    func clicked(_ event: NSEvent?) {}
    func hoverChanged() {}
    func pressChanged() {}

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ on: Bool) {
        guard isHovered != on else { return }
        isHovered = on
        hoverChanged()
    }

    // MARK: Click and drag

    /// One target, apart from its buttons.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is ShelfButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressedAt = event.locationInWindow
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { clicked(event) }
    }

    override func accessibilityPerformPress() -> Bool {
        clicked(nil)
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPressed, hypot(event.locationInWindow.x - pressedAt.x, event.locationInWindow.y - pressedAt.y) > 4 else { return }
        let things = dragged()
        guard !things.isEmpty else { return }
        isPressed = false
        let at = convert(event.locationInWindow, from: nil)
        let items = things.enumerated().map { i, thing in
            let item = NSDraggingItem(pasteboardWriter: thing.writer)
            // Several lie on each other like a small pile.
            let step = CGFloat(min(i, 4)) * 7
            item.setDraggingFrame(NSRect(x: at.x - thing.size.width / 2 + step, y: at.y - thing.size.height / 2 + step, width: thing.size.width, height: thing.size.height), contents: thing.image)
            return item
        }
        setHovered(false)
        host?.dragBegan()
        beginDraggingSession(with: items, event: event, source: self)
    }

    /// Copy only, so dropping a file in a folder never moves it out of its own.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) { host?.dragMoved(to: screenPoint) }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        host?.dragEnded(dropped: operation != [])
    }

    /// A round mark that pops up in the middle of `area`, then fades.
    func flash(_ isGood: Bool, in area: NSRect) {
        subviews.filter { $0 is FlashMark }.forEach { $0.removeFromSuperview() }
        let mark = FlashMark(isGood: isGood)
        mark.setFrameOrigin(NSPoint(x: area.midX - 19, y: area.midY - 19))
        addSubview(mark)
        mark.play()
    }
}

final class FlashMark: NSImageView {
    init(isGood: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 38, height: 38))
        image = ShelfStyle.symbol(isGood ? "checkmark" : "xmark", 17, .bold)
        contentTintColor = .white
        wantsLayer = true
        layer?.backgroundColor = (isGood ? NSColor.systemGreen : .systemRed).cgColor
        layer?.cornerRadius = 19
    }

    required init?(coder: NSCoder) { fatalError() }

    func play() {
        Motion.appear(layer, delay: 0)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.9))
            guard let self else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                self.animator().alphaValue = 0
            }
            self.removeFromSuperview()
        }
    }
}

/// A round-ended button: the tabs, and what to do with picked ones.
final class Pill: ShelfCell {
    static let height: CGFloat = 26
    private let icon = NSImageView()
    private let title = ShelfStyle.label(12, .white, .semibold)
    var action: () -> Void = {}
    var things: () -> [Dragged] = { [] }
    var fill: NSColor { didSet { recolor() } }
    var ink: NSColor { didSet { recolor() } }
    /// With its words, or only its icon.
    var isWide = true { didSet { title.animator().alphaValue = isWide ? 1 : 0 } }
    var width: CGFloat { isWide ? title.frame.maxX + 11 : 34 }

    init(_ text: String, symbol: String? = nil, fill: NSColor, ink: NSColor = .white, action: @escaping () -> Void = {}) {
        self.fill = fill
        self.ink = ink
        super.init(frame: .zero)
        self.action = action
        if let symbol {
            icon.image = ShelfStyle.symbol(symbol, 12)
            addSubview(icon)
        }
        addSubview(title)
        layer?.cornerRadius = Self.height / 2
        layer?.masksToBounds = true
        title.stringValue = text
        setAccessibilityLabel(text)
        icon.frame = NSRect(x: 8, y: 4, width: 18, height: 18)
        title.frame = NSRect(x: symbol == nil ? 11 : 31, y: 5, width: ceil(title.fittingSize.width) + 1, height: 16)
        setFrameSize(NSSize(width: width, height: Self.height))
        recolor()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func recolor() {
        layer?.backgroundColor = (isHovered && fill == .clear ? ShelfStyle.card : fill).cgColor
        let color = isHovered && fill == .clear ? .white : ink
        title.textColor = color
        icon.contentTintColor = color
    }

    override func hoverChanged() { recolor() }
    override func pressChanged() { Motion.scale(layer, to: isPressed ? 0.95 : 1, response: 0.2) }
    override func clicked(_ event: NSEvent?) { action() }
    override func dragged() -> [Dragged] { things() }
}

/// A small dark label that stays readable on any picture.
final class Chip: NSView {
    private let label = ShelfStyle.label(10.5, .white, .medium)
    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            isHidden = newValue.isEmpty
            let width = ceil(label.fittingSize.width)
            label.frame = NSRect(x: 6, y: 1.5, width: width, height: 14)
            setFrameSize(NSSize(width: width + 12, height: 17))
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = ShelfStyle.glass.cgColor
        layer?.cornerRadius = 6
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// What every tab is a row of: one card, with its buttons in a capsule at the top right.
class ShelfCard: ShelfCell {
    static let size = NSSize(width: 144, height: 90)
    /// What the pointer passes on its way to the buttons.
    static let top: CGFloat = 32
    let face = NSView()
    private(set) var capsule: NSView?

    override init(frame: NSRect) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        face.wantsLayer = true
        face.frame = bounds
        face.layer?.cornerRadius = 12
        face.layer?.cornerCurve = .continuous
        face.layer?.masksToBounds = true
        face.layer?.backgroundColor = ShelfStyle.card.cgColor
        addSubview(face)
        outline(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// From the right end to the left.
    func buttons() -> [ShelfButton] { [] }

    func outline(_ isLit: Bool, width: CGFloat = 2) {
        face.layer?.borderColor = (isLit ? ShelfStyle.accent : NSColor(white: 1, alpha: 0.13)).cgColor
        face.layer?.borderWidth = isLit ? width : 1
    }

    override func hoverChanged() {
        // Above its neighbours while it's larger.
        layer?.zPosition = isHovered ? 1 : 0
        Motion.scale(layer, to: isHovered ? 1.04 : 1)
        outline(isHovered)
        capsule?.removeFromSuperview()
        capsule = nil
        let row = isHovered ? buttons() : []
        guard !row.isEmpty else { return }
        let width = CGFloat(row.count) * 23 + 6
        let capsule = NSView(frame: NSRect(x: Self.size.width - width - 6, y: 6, width: width, height: 24))
        capsule.wantsLayer = true
        capsule.layer?.backgroundColor = ShelfStyle.glass.cgColor
        capsule.layer?.cornerRadius = 12
        capsule.layer?.borderWidth = 1
        capsule.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        for (i, button) in row.enumerated() {
            button.frame = NSRect(x: width - 3 - 23 * CGFloat(i + 1), y: 1, width: 23, height: 22)
            capsule.addSubview(button)
        }
        addSubview(capsule)
        self.capsule = capsule
        Motion.appear(capsule.layer, delay: 0)
    }

    override func pressChanged() { Motion.scale(layer, to: isPressed ? 0.97 : isHovered ? 1.04 : 1, response: 0.2) }

    func flash(_ isGood: Bool) { flash(isGood, in: NSRect(x: 0, y: 8, width: Self.size.width, height: Self.size.height)) }
    func animateIn(delay: Double) { Motion.appear(layer, delay: delay) }
}

/// One screenshot or recording: drag it out, click to copy, or use its buttons.
final class ShelfTile: ShelfCard {
    private(set) var shot: Screenshot?
    private let age = Chip()
    private let length = Chip()
    private let hasDetails: Bool
    var hasPicture: Bool { face.layer?.contents != nil }
    private var pick: ShelfButton?
    private var loading: Operation?
    private var note: Task<Void, Never>?
    private var isReading = false
    private var isResting = false

    var isPicked = false { didSet { if isPicked != oldValue { refreshPick() } } }
    var onPick: ((Screenshot) -> Void)?
    /// All that go along when this one is dragged.
    var together: ((Screenshot) -> [Dragged])?

    init(hasDetails: Bool = true) {
        self.hasDetails = hasDetails
        super.init(frame: .zero)
        face.layer?.contentsGravity = .resizeAspectFill
        age.text = ""
        length.text = ""
        addSubview(age)
        addSubview(length)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func say(_ text: String) {
        age.text = hasDetails ? text : ""
        age.setFrameOrigin(NSPoint(x: 6, y: Self.size.height - 23))
    }

    func show(_ shot: Screenshot, now: Date = Date()) {
        if self.shot != shot || !hasPicture { clear() }
        self.shot = shot
        note?.cancel()
        let when = ScreenshotFolder.age(of: shot.taken, now: now)
        say(when)
        setAccessibilityLabel("\(shot.isRecording ? "Recording" : "Screenshot"), \(when)")
        setAccessibilityHelp("Press to copy")
        guard !hasPicture else { return }
        if shot.isRecording {
            if let image = Thumbnail.ready(shot.url, filling: Self.size) {
                set(image, of: shot)
            } else {
                Thumbnail.icon(shot.url, size: NSSize(width: 240, height: 240)) { [weak self] image in
                    if let image { Thumbnail.keep(image, of: shot.url, filling: Self.size) }
                    self?.set(image, of: shot, fades: true)
                }
            }
            if let item = MDItemCreateWithURL(nil, shot.url as CFURL), let seconds = MDItemCopyAttribute(item, kMDItemDurationSeconds) as? Double {
                length.text = String(format: "▶ %d:%02d", Int(seconds) / 60, Int(seconds) % 60)
            } else {
                length.text = "▶"
            }
            length.setFrameOrigin(NSPoint(x: Self.size.width - length.frame.width - 6, y: Self.size.height - 23))
        } else {
            if let image = Thumbnail.ready(shot.url, filling: Self.size) { return set(image, of: shot) }
            loading = Thumbnail.load(shot.url, filling: Self.size) { [weak self] in self?.set($0, of: shot, fades: true) }
        }
    }

    private func set(_ image: CGImage?, of shot: Screenshot, fades: Bool = false) {
        guard self.shot == shot else { return }
        // A sliver (a slip of the mouse) is shown as it is, not blown up.
        let isSmall = image.map { CGFloat(min($0.width, $0.height)) < Self.size.height } ?? false
        face.layer?.contentsScale = 2
        face.layer?.contentsGravity = isSmall ? .center : .resizeAspectFill
        face.layer?.contents = image
        guard fades, image != nil, !Motion.isReduced else { return }
        let fade = CATransition()
        fade.duration = 0.15
        face.layer?.add(fade, forKey: "contents")
    }

    /// Drops the picture, so a tile out of sight holds nothing.
    func clear() {
        loading?.cancel()
        loading = nil
        shot = nil
        face.layer?.contents = nil
        length.text = ""
        isPicked = false
        setHovered(false)
        subviews.filter { $0 is FlashMark }.forEach { $0.removeFromSuperview() }
    }

    // MARK: Hover

    override func hoverChanged() {
        super.hoverChanged()
        refreshPick()
        if !isHovered { rest(false) }
    }

    /// Resting on the picture shows it large; reaching for a button doesn't.
    override func mouseMoved(with event: NSEvent) {
        rest(convert(event.locationInWindow, from: nil).y > Self.top && !isPressed)
    }

    private func rest(_ on: Bool) {
        guard isResting != on else { return }
        isResting = on
        host?.rest(on: on ? shot : nil)
    }

    override func buttons() -> [ShelfButton] {
        guard let shot else { return [] }
        let trash = ShelfButton(symbol: "trash", label: "Move to Trash", size: 11) { [weak self] in self?.host?.trash(shot) }
        if shot.isRecording { return [trash, ShelfButton(symbol: "play.fill", label: "Play it", size: 11) { [weak self] in self?.host?.open(shot.url) }] }
        return [
            trash,
            ShelfButton(symbol: "pencil", label: "Mark up in Preview", size: 12) { [weak self] in self?.host?.markUp(shot) },
            ShelfButton(symbol: "eye.slash", label: "Hide private details", size: 10.5) { [weak self] in self?.host?.hideDetails(in: shot) },
            ShelfButton(symbol: "text.viewfinder", label: "Copy the text in it", size: 12) { [weak self] in self?.readText() },
        ]
    }

    /// The mark for picking several; a picked one keeps it.
    private func refreshPick() {
        outline(isHovered || isPicked, width: isPicked ? 3 : 2)
        pick?.removeFromSuperview()
        pick = nil
        guard hasDetails, isHovered || isPicked, let shot else { return }
        let button = ShelfButton(symbol: "circle", label: isPicked ? "Leave out" : "Pick several, then drag them together") { [weak self] in self?.onPick?(shot) }
        button.image = ShelfStyle.symbol(isPicked ? "checkmark.circle.fill" : "circle.fill", 15)?
            .withSymbolConfiguration(.init(paletteColors: isPicked ? [.white, ShelfStyle.accent] : [ShelfStyle.glass]))
        button.wantsLayer = true
        button.layer?.cornerRadius = 9
        button.layer?.borderWidth = 1.5
        button.layer?.borderColor = NSColor.white.cgColor
        button.frame = NSRect(x: 7, y: 9, width: 18, height: 18)
        addSubview(button)
        pick = button
    }

    // MARK: What it does

    override func pressChanged() {
        if isPressed { rest(false) }
        super.pressChanged()
    }

    override func clicked(_ event: NSEvent?) {
        guard let shot, let host else { return }
        if hasDetails, event.map({ !$0.modifierFlags.isDisjoint(with: [.command, .shift]) }) ?? false { onPick?(shot); return }
        let isCopied = host.copy(shot)
        tell(isCopied ? "Copied" : "Couldn't copy", isGood: isCopied)
    }

    func readText() {
        guard let shot, let host, !isReading else { return }
        isReading = true
        note?.cancel()
        say("Reading…")
        host.readText(in: shot) { [weak self] isFound in
            guard let self else { return }
            self.isReading = false
            if self.shot == shot { self.tell(isFound ? "Text copied" : "No text found", isGood: isFound) }
        }
    }

    private func tell(_ text: String, isGood: Bool) {
        flash(isGood)
        note?.cancel()
        say(text)
        note = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled, let self, let shot = self.shot else { return }
            self.say(ScreenshotFolder.age(of: shot.taken, now: Date()))
        }
    }

    override func dragged() -> [Dragged] {
        guard let shot else { return [] }
        return together?(shot) ?? [dragged(shot)]
    }

    /// The file itself: apps attach it, Finder copies it, and it stays in its folder.
    func dragged(_ shot: Screenshot) -> Dragged {
        let image = shot == self.shot ? (face.layer?.contents).map { NSImage(cgImage: $0 as! CGImage, size: .zero) } : nil
        var size = Self.size
        if let image, image.size.width > 0 {
            let scale = min(size.width / image.size.width, size.height / image.size.height)
            size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        }
        return Dragged(writer: shot.url as NSURL, image: image ?? NSWorkspace.shared.icon(forFile: shot.url.path), size: image == nil ? NSSize(width: 64, height: 64) : size)
    }

}

/// A file, from Downloads or parked.
final class FileCard: ShelfCard {
    let url: URL
    private let icon = NSImageView()
    private let title = ShelfStyle.label(12, .white, .medium)
    private let details = ShelfStyle.label(10.5, ShelfStyle.quiet)
    private let ending: [(String, String, () -> Void)]

    /// Changed since, as a download that's still coming in.
    func say(_ text: String) {
        guard details.stringValue != text else { return }
        details.stringValue = text
        setAccessibilityLabel("\(url.lastPathComponent), \(text)")
        loadIcon()
    }

    private func loadIcon() {
        let url = url
        Thumbnail.icon(url, size: NSSize(width: 52, height: 36)) { [weak self] image in
            self?.icon.image = image.map { NSImage(cgImage: $0, size: .zero) } ?? NSWorkspace.shared.icon(forFile: url.path)
        }
    }

    /// `ending`: symbol, words and action of its buttons, from the right.
    init(_ url: URL, details text: String, host: ShelfHost?, ending: [(String, String, () -> Void)]) {
        self.url = url
        self.ending = ending
        super.init(frame: .zero)
        self.host = host
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.imageAlignment = .alignLeft
        icon.frame = NSRect(x: 10, y: 9, width: 52, height: 36)
        title.stringValue = url.lastPathComponent
        title.lineBreakMode = .byTruncatingMiddle
        title.frame = NSRect(x: 9, y: 50, width: Self.size.width - 18, height: 16)
        details.stringValue = text
        details.frame = NSRect(x: 9, y: 66, width: Self.size.width - 18, height: 14)
        [icon, title, details].forEach(addSubview)
        toolTip = url.lastPathComponent
        setAccessibilityLabel("\(url.lastPathComponent), \(text)")
        setAccessibilityHelp("Press to copy the file")
        loadIcon()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func buttons() -> [ShelfButton] { ending.map { ShelfButton(symbol: $0.0, label: $0.1, size: 11, action: $0.2) } }
    override func clicked(_ event: NSEvent?) { flash(host?.copyFiles([url]) ?? false) }
    override func dragged() -> [Dragged] { [Dragged(writer: url as NSURL, image: NSWorkspace.shared.icon(forFile: url.path), size: NSSize(width: 56, height: 56))] }
}

final class TextCard: ShelfCard {
    let item: CopiedText

    init(_ item: CopiedText, host: ShelfHost?) {
        self.item = item
        super.init(frame: .zero)
        self.host = host
        let words = NSTextField(wrappingLabelWithString: item.line)
        words.font = .systemFont(ofSize: 12, weight: .medium)
        words.textColor = .white
        words.isSelectable = false
        words.maximumNumberOfLines = 3
        words.cell?.truncatesLastVisibleLine = true
        words.frame = NSRect(x: 9, y: 9, width: Self.size.width - 18, height: 48)
        let when = ShelfStyle.label(10.5, ShelfStyle.quiet)
        when.stringValue = ScreenshotFolder.age(of: item.copied, now: Date())
        when.frame = NSRect(x: 9, y: 66, width: Self.size.width - 18, height: 14)
        addSubview(words)
        addSubview(when)
        toolTip = String(item.text.prefix(600))
        setAccessibilityLabel(item.line)
        setAccessibilityHelp("Press to copy it again")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func buttons() -> [ShelfButton] { [ShelfButton(symbol: "xmark", label: "Take off the list", size: 10.5) { [weak self] in self.map { $0.host?.forget($0.item.text) } }] }

    override func clicked(_ event: NSEvent?) {
        flash(true)
        host?.copyText(item.text)
    }

    override func dragged() -> [Dragged] {
        let words = NSAttributedString(string: String(item.line.prefix(60)), attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white])
        let size = NSSize(width: ceil(words.size().width) + 20, height: 28)
        let image = NSImage(size: size, flipped: false) { rect in
            ShelfStyle.selected.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            words.draw(at: NSPoint(x: 10, y: 6))
            return true
        }
        return [Dragged(writer: item.text as NSString, image: image, size: size)]
    }
}

/// Where dragged files land.
final class ParkingZone: NSView {
    private let border = CAShapeLayer()
    private let icon = NSImageView()
    private let label = ShelfStyle.label(12, .white, .semibold)
    var isLit = false { didSet { if isLit != oldValue { recolor() } } }

    init() {
        super.init(frame: NSRect(origin: .zero, size: ShelfCard.size))
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        border.path = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: 12, cornerHeight: 12, transform: nil)
        border.fillColor = nil
        border.lineWidth = 1.5
        border.lineDashPattern = [5, 4]
        layer?.addSublayer(border)
        icon.image = ShelfStyle.symbol("tray.and.arrow.down", 18, .regular)
        icon.wantsLayer = true
        icon.frame = NSRect(x: 52, y: 42, width: 40, height: 28)
        label.alignment = .center
        label.frame = NSRect(x: 4, y: 21, width: ShelfCard.size.width - 8, height: 16)
        addSubview(icon)
        addSubview(label)
        recolor()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func recolor() {
        let ink = isLit ? NSColor(red: 0.66, green: 0.8, blue: 1, alpha: 1) : ShelfStyle.quiet
        label.stringValue = isLit ? "Let go to keep it" : "Drop files here"
        label.textColor = ink
        icon.contentTintColor = ink
        border.strokeColor = (isLit ? ShelfStyle.accent : NSColor(white: 1, alpha: 0.28)).cgColor
        layer?.backgroundColor = isLit ? NSColor(red: 0.047, green: 0.1, blue: 0.17, alpha: 1).cgColor : nil
        Motion.scale(icon.layer, to: isLit ? 1.12 : 1)
    }
}
