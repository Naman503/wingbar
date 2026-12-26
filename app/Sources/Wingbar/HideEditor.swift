import AppKit
import ImageIO
import UniformTypeIdentifiers
import WingbarCore

/// Covering private details in a picture. Positions are fractions of the
/// picture, from its bottom left.
enum Hiding {
    enum Style: Int { case cover, blur }

    static func paint(_ boxes: [CGRect], style: Style, over image: CGImage, in area: CGRect, on context: CGContext) {
        for box in boxes {
            let rect = CGRect(x: area.minX + box.minX * area.width, y: area.minY + box.minY * area.height, width: box.width * area.width, height: box.height * area.height)
            guard style == .blur, let soft = blurred(box, of: image) else {
                context.setFillColor(CGColor(red: 0.063, green: 0.075, blue: 0.094, alpha: 1))
                context.fill(rect)
                continue
            }
            context.interpolationQuality = .high
            context.draw(soft, in: rect)
        }
    }

    /// A soft, made-up pattern in the colour around the box. Nothing of what was
    /// written there goes into it, so nothing can be worked out from it.
    private static func blurred(_ box: CGRect, of image: CGImage) -> CGImage? {
        let width = CGFloat(image.width), height = CGFloat(image.height), whole = CGRect(x: 0, y: 0, width: width, height: height)
        let area = CGRect(x: box.minX * width, y: (1 - box.maxY) * height, width: box.width * width, height: box.height * height).integral
        // Just outside: above, below, left or right, whichever is in the picture.
        let edges = [CGRect(x: area.minX, y: area.minY - 3, width: area.width, height: 2), CGRect(x: area.minX, y: area.maxY + 1, width: area.width, height: 2),
                     CGRect(x: area.minX - 3, y: area.minY, width: 2, height: area.height), CGRect(x: area.maxX + 1, y: area.minY, width: 2, height: area.height)]
        var around: [UInt8] = [128, 128, 128, 255]
        if let edge = edges.first(where: { whole.contains($0) && !$0.isEmpty }), let part = image.cropping(to: edge) {
            CGContext(data: &around, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let rows = 3, columns = min(200, max(3, Int(area.width / max(area.height, 1) * 4)))
        let isLight = around[0...2].reduce(0) { $0 + Int($1) } > 384
        var pixels: [UInt8] = [], seed: UInt64 = 7
        for _ in 0..<rows * columns {
            // The same pattern every time, so it holds still while drawn again.
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let amount = Double(seed >> 33) / Double(UInt32.max >> 1) * 0.4 + 0.08
            pixels += around[0...2].map { UInt8(Double($0) * (1 - amount) + (isLight ? 60 : 200) * amount) } + [255]
        }
        return pixels.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }

    /// Full size and the right way up, as it's shown and read; a rotated picture
    /// would otherwise be covered in the wrong place.
    private static func upright(_ source: CGImageSource) -> CGImage? {
        guard let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = about[kCGImagePropertyPixelWidth] as? Int, let height = about[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let turn = (about[kCGImagePropertyOrientation] as? Int) ?? 1
        guard turn != 1 else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ] as CFDictionary)
    }

    /// A new picture beside the original, marked as a screenshot so the shelf shows it.
    static func save(_ url: URL, hiding boxes: [CGRect], style: Style) -> URL? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = upright(source),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: whole)
        paint(boxes, style: style, over: image, in: whole, on: context)
        let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent + " hidden"
        var target = folder.appendingPathComponent(name + ".png"), number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name) \(number).png")
            number += 1
        }
        // Only the resolution is carried over, no other details of the original.
        let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let kept = about.filter { [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight].contains($0.key) }
        let hidden = folder.appendingPathComponent(".\(UUID().uuidString).png")
        guard let result = context.makeImage(), let destination = CGImageDestinationCreateWithURL(hidden as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, result, kept as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        setxattr(hidden.path, "com.apple.metadata:kMDItemIsScreenCapture", "1", 1, 0, 0)
        guard (try? FileManager.default.moveItem(at: hidden, to: target)) != nil else {
            try? FileManager.default.removeItem(at: hidden)
            return nil
        }
        return target
    }
}

/// The picture with what's hidden: drag to hide more, click a box to show it again.
final class HideCanvas: NSView {
    let image: CGImage
    private(set) var boxes: [CGRect] = []
    var style = Hiding.Style.cover { didSet { needsDisplay = true } }
    var onChange: () -> Void = {}
    private var past: [[CGRect]] = []
    private var start: NSPoint?
    private var drawn: CGRect?

    init(image: CGImage, size: NSSize) {
        self.image = image
        super.init(frame: NSRect(origin: .zero, size: size))
        setAccessibilityLabel("Picture. Drag over what should be hidden.")
    }

    required init?(coder: NSCoder) { fatalError() }

    var canUndo: Bool { !past.isEmpty }

    func change(to new: [CGRect]) {
        past.append(boxes)
        boxes = new
        needsDisplay = true
        onChange()
    }

    func undo() {
        guard let last = past.popLast() else { return }
        boxes = last
        needsDisplay = true
        onChange()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        Hiding.paint(boxes, style: style, over: image, in: bounds, on: context)
        if let drawn {
            context.setFillColor(ShelfStyle.accent.withAlphaComponent(0.3).cgColor)
            context.fill(drawn)
            context.setStrokeColor(ShelfStyle.accent.cgColor)
            context.stroke(drawn.insetBy(dx: 0.5, dy: 0.5), width: 1.5)
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil) }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let now = convert(event.locationInWindow, from: nil)
        drawn = CGRect(x: min(start.x, now.x), y: min(start.y, now.y), width: abs(now.x - start.x), height: abs(now.y - start.y)).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil; drawn = nil; needsDisplay = true }
        let point = convert(event.locationInWindow, from: nil)
        if let drawn, drawn.width > 4, drawn.height > 4 {
            change(to: boxes + [CGRect(x: drawn.minX / bounds.width, y: drawn.minY / bounds.height, width: drawn.width / bounds.width, height: drawn.height / bounds.height)])
        } else {
            let at = CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)
            if let index = boxes.lastIndex(where: { $0.contains(at) }) {
                var left = boxes
                left.remove(at: index)
                change(to: left)
            }
        }
    }
}

/// The window for it, opened from a picture's button. It runs as a second
/// Wingbar that ends with the window, so the memory it needs goes with it.
@MainActor
final class HideEditor: NSObject, NSWindowDelegate {
    nonisolated private static let flag = "--hide-details"
    nonisolated static var isAsked: Bool { CommandLine.arguments.dropFirst().first == flag }
    private static var open: HideEditor?

    let window: NSWindow
    let canvas: HideCanvas
    private let shot: Screenshot
    private let onSave: (URL) -> Void
    private let hint = NSTextField(labelWithString: "Looking for private details…")
    private let message = NSTextField(labelWithString: "Saves a new picture. The original stays as it is.")
    private var undoButton: NSButton!
    private var saveButton: NSButton!

    static func show(_ shot: Screenshot) {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [flag, shot.url.path]
        do { try process.run() } catch { NSSound.beep() }
    }

    /// The second Wingbar: this window and nothing else.
    nonisolated static func run() -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let shot = Screenshot(url: URL(fileURLWithPath: CommandLine.arguments.dropFirst(2).first ?? ""), taken: Date())
            guard let editor = HideEditor(shot, on: NSScreen.main ?? NSScreen.screens[0], onSave: { ScreenshotClipboard.copy($0, to: .general) }) else {
                NSSound.beep()
                exit(1)
            }
            open = editor
            editor.window.center()
            // The user just clicked for this window, so it may come forward.
            app.activate(ignoringOtherApps: true)
            editor.window.makeKeyAndOrderFront(nil)
            editor.window.orderFrontRegardless()
            editor.look()
            app.run()
        }
        exit(0)
    }

    init?(_ shot: Screenshot, on screen: NSScreen, onSave: @escaping (URL) -> Void) {
        let room = NSSize(width: min(1100, screen.visibleFrame.width - 120), height: screen.visibleFrame.height - 220)
        guard let image = Thumbnail.whole(shot.url, fitting: room) else { return nil }
        self.shot = shot
        self.onSave = onSave
        // Small ones are shown up to twice their size, to be easier to work on.
        let natural = NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
        let grow = max(1, min(2, 640 / natural.width, room.height / natural.height))
        let size = NSSize(width: (natural.width * grow).rounded(), height: (natural.height * grow).rounded())
        canvas = HideCanvas(image: image, size: size)
        let edge: CGFloat = 24, bar: CGFloat = 52
        let whole = NSSize(width: max(size.width + edge * 2, 700), height: size.height + edge * 2 + bar * 2)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: whole), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Hide Details"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.delegate = self

        let content = NSView(frame: NSRect(origin: .zero, size: whole))
        let back = NSView(frame: NSRect(x: 0, y: bar, width: whole.width, height: whole.height - bar * 2))
        back.wantsLayer = true
        back.layer?.backgroundColor = NSColor(white: 0.055, alpha: 1).cgColor
        canvas.setFrameOrigin(NSPoint(x: ((whole.width - size.width) / 2).rounded(), y: edge))
        back.addSubview(canvas)

        let style = NSSegmentedControl(labels: ["Cover", "Blur"], trackingMode: .selectOne, target: self, action: #selector(styleChanged))
        style.selectedSegment = 0
        undoButton = NSButton(title: "Undo", target: self, action: #selector(undoLast))
        undoButton.keyEquivalent = "z"
        undoButton.keyEquivalentModifierMask = .command
        undoButton.isEnabled = false
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        saveButton = NSButton(title: "Save and Copy", target: self, action: #selector(save))
        saveButton.keyEquivalent = "\r"
        saveButton.isEnabled = false
        for (label, size) in [(hint, 13.0), (message, 12.0)] {
            label.font = .systemFont(ofSize: size)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        func strip(_ views: [NSView], stretching: NSView, y: CGFloat) -> NSView {
            let row = NSStackView(views: views)
            row.translatesAutoresizingMaskIntoConstraints = true
            row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
            row.spacing = 12
            stretching.setContentHuggingPriority(.init(1), for: .horizontal)
            stretching.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            row.frame = NSRect(x: 0, y: y, width: whole.width, height: bar)
            return row
        }
        [back, strip([style, hint, undoButton], stretching: hint, y: whole.height - bar), strip([message, cancel, saveButton], stretching: message, y: 0)].forEach(content.addSubview)
        window.contentView = content
        canvas.onChange = { [weak self] in
            guard let self else { return }
            self.undoButton.isEnabled = self.canvas.canUndo
            self.saveButton.isEnabled = !self.canvas.boxes.isEmpty
        }
    }

    /// Hides what it finds right away; a click shows it again.
    func look() {
        Task { [weak self, shot] in
            let found = await PictureReader.read(shot.url)
            guard let self else { return }
            // A little wider than the letters.
            let boxes = (found?.hidden ?? []).map { box -> CGRect in
                let edge = box.height * 0.22
                return box.insetBy(dx: -edge * self.canvas.bounds.height / self.canvas.bounds.width, dy: -edge).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            if !boxes.isEmpty { self.canvas.change(to: self.canvas.boxes + boxes) }
            self.hint.stringValue = boxes.isEmpty ? "Drag over anything private."
                : "\(boxes.count) found for you. Drag over anything else, or click one to show it again."
        }
    }

    @objc private func styleChanged(_ control: NSSegmentedControl) { canvas.style = Hiding.Style(rawValue: control.selectedSegment) ?? .cover }
    @objc private func undoLast() { canvas.undo() }
    @objc private func cancel() { window.close() }

    @objc private func save() {
        guard let url = Hiding.save(shot.url, hiding: canvas.boxes, style: canvas.style) else {
            message.stringValue = "Couldn't save it in that folder."
            message.textColor = .systemRed
            return
        }
        onSave(url)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        if Self.open === self { exit(0) }
    }
}
