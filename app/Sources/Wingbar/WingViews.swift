import AppKit

/// Borderless, non-activating panel for drawing on or near the menu bar.
/// Clicking it never steals focus from the app you're in.
class BarPanel: NSPanel {
    /// `desktopsOnly`: on every desktop Space but never on a full-screen one, and
    /// not stationary, so a Space swipe slides it along with each desktop's menu
    /// bar (exactly like the native icons) and it's simply absent over full-screen
    /// apps. Otherwise it's on every Space, full-screen ones included, and stays
    /// put during swipes (for revealing the bar in full screen, and popups).
    /// `ownSpaceOnly`: lives only on the Space it's first shown on (a full-screen
    /// app's), so leaving that Space leaves it behind: it can't show up on the
    /// next Space for even a frame, whatever the timing of Wingbar's reaction.
    init(level: NSWindow.Level, desktopsOnly: Bool = false, ownSpaceOnly: Bool = false) {
        self.perSpace = false
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        self.level = level
        collectionBehavior = desktopsOnly ? [.canJoinAllSpaces, .ignoresCycle, .fullScreenNone]
            : ownSpaceOnly ? [.ignoresCycle, .fullScreenAuxiliary]
            : [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    private let perSpace: Bool

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Re-joins left on the current Space since the last Space change. In some
    /// states macOS never reports a panel as on the active Space, so retrying
    /// forever would hide and re-show it every second (a visible flicker).
    private var rejoinAttempts = 0

    /// Call when the active Space changes: allows fresh re-join attempts.
    func spaceChanged() { rejoinAttempts = 0 }

    /// Whether the window server really has it on screen. After hours of use a
    /// panel was seen getting its new size and content without being drawn
    /// anywhere, each time it was ordered in again.
    var isReallyShown: Bool {
        guard windowNumber > 0, let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowNumber)) as? [[String: Any]] else { return false }
        return list.first?[kCGWindowIsOnscreen as String] as? Bool == true
    }

    /// Shows the panel on the Space the user is looking at. A panel brought
    /// forward while a full-screen Space is active gets attached to that Space
    /// (that's what .fullScreenAuxiliary allows), and it then stays "visible"
    /// there while missing from every desktop. Re-ordering it brings it back.
    /// Returns true if it had to be moved.
    @discardableResult
    func showOnActiveSpace() -> Bool {
        guard isVisible else {
            orderFrontRegardless()
            return false
        }
        // A per-Space panel left on another Space: bring it to this one.
        if perSpace {
            guard !isOnActiveSpace else { return false }
            orderOut(nil)
            orderFrontRegardless()
            return true
        }
        guard !isOnActiveSpace, rejoinAttempts < 2 else { return false }
        rejoinAttempts += 1
        orderOut(nil)
        orderFrontRegardless()
        return true
    }
}

/// One icon, drawn like a native menu bar item: no hover effect, a rounded
/// highlight while pressed or while its menu is open.
final class WingButton: NSView {
    var image: NSImage? { didSet { if image !== oldValue { needsDisplay = true } } }
    var scale: CGFloat = 1 { didSet { needsDisplay = true } }
    /// Horizontal inset of the highlight from the button's edges.
    var highlightInset: CGFloat = 0
    var isHighlighted = false { didSet { needsDisplay = true } }
    /// A small dot: this (watched) icon changed since it was last clicked.
    var showsDot = false { didSet { if showsDot != oldValue { needsDisplay = true } } }
    var onClick: ((WingButton) -> Void)?
    var onRightClick: ((WingButton, NSEvent) -> Void)?
    /// ⌘-drag, like real menu bar icons: called with the drop point (screen coordinates).
    var onCommandDrop: ((WingButton, NSPoint) -> Void)?
    /// Called when a ⌘-drag starts and ends, so the Left Wing stays up meanwhile.
    var onDragStateChange: ((Bool) -> Void)?
    private var dragStart: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Drawn into its own layer and redrawn only when asked, so the window
        // server composites it as is during Space swipes (no half-drawn frames).
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }
    /// A copy of the icon that follows the pointer anywhere along the bar (the
    /// Left Wing panel itself ends at the notch).
    private var ghost: NSPanel?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
        if event.modifierFlags.contains(.command), onCommandDrop != nil {
            dragStart = NSEvent.mouseLocation
            return
        }
        isHighlighted = true
        onClick?(self)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let window else { return }
        let pointer = NSEvent.mouseLocation
        if ghost == nil {
            guard abs(pointer.x - dragStart.x) > 3 else { return }
            ghost = makeGhost(at: window.convertToScreen(convert(bounds, to: nil)))
            alphaValue = 0.25
            onDragStateChange?(true)
        }
        guard let ghost else { return }
        let start = window.convertToScreen(convert(bounds, to: nil))
        ghost.setFrameOrigin(NSPoint(x: start.minX + pointer.x - dragStart.x, y: start.minY))
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        guard let ghost else { return } // ⌘-click without a drag does nothing, like the menu bar
        self.ghost = nil
        let drop = NSEvent.mouseLocation
        alphaValue = 1
        onDragStateChange?(false)
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; ghost.animator().alphaValue = 0 },
                                            completionHandler: { ghost.orderOut(nil) })
        onCommandDrop?(self, drop)
    }

    private func makeGhost(at frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let copy = WingButton(frame: NSRect(origin: .zero, size: frame.size))
        copy.image = image
        copy.scale = scale
        copy.alphaValue = 0.85
        panel.contentView = copy
        panel.orderFrontRegardless()
        return panel
    }

    override func rightMouseDown(with event: NSEvent) {
        isHighlighted = true
        onRightClick?(self, event)
        isHighlighted = false
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // The window server sends clicks on fully transparent pixels to whatever is
        // below, so give the whole button a 1/255 fill: invisible, but hit-testable.
        NSColor.black.withAlphaComponent(1 / 255).setFill()
        bounds.fill()
        if isHighlighted {
            let height = min(bounds.height - 8, 26)
            let rect = NSRect(x: highlightInset, y: (bounds.height - height) / 2, width: bounds.width - highlightInset * 2, height: height)
            (dark ? NSColor.white.withAlphaComponent(0.2) : NSColor.black.withAlphaComponent(0.12)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
        }
        guard let image else { return }
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        if image.isTemplate {
            Self.tinted(image, with: dark ? .white : .black).draw(in: rect)
        } else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if showsDot {
            let d: CGFloat = 5
            let dot = NSRect(x: min(rect.maxX - 1, bounds.maxX - d - 1), y: min(rect.maxY - d + 2, bounds.maxY - d - 2), width: d, height: d)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    static func tinted(_ image: NSImage, with color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}

/// A row in the list-style overflow: icon + name, highlighted on hover like a menu item.
final class WingRow: NSView {
    let icon: NSImage?
    let title: String
    var onClick: ((WingRow) -> Void)?
    var onRightClick: ((WingRow, NSEvent) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    init(icon: NSImage?, title: String) {
        self.icon = icon
        self.title = title
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }


    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return rightMouseDown(with: event) }
        onClick?(self)
    }
    override func rightMouseDown(with event: NSEvent) { onRightClick?(self, event) }

    override func draw(_ dirtyRect: NSRect) {
        if hovering {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        let textColor: NSColor = hovering ? .white : .labelColor
        if let icon {
            // Captured icons keep the bar's height; fit them in a 30 × 20 box.
            let ratio = icon.size.width / max(icon.size.height, 1)
            var h: CGFloat = 20, w = h * ratio
            if w > 30 { w = 30; h = w / ratio }
            let rect = NSRect(x: 12 + (30 - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
            if icon.isTemplate { WingButton.tinted(icon, with: textColor).draw(in: rect) } else {
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: textColor]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: 52, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }

    static func width(for title: String) -> CGFloat {
        (title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width + 52 + 18
    }
}

/// Rounded, translucent container matching system menus: Liquid Glass on macOS 26,
/// the menu material before that.
enum GlassBackground {
    static func make(cornerRadius: CGFloat, content: NSView) -> NSView {
        // NSGlassEffectView is in the macOS 26 SDK (Swift 6.2 toolchains); older
        // Xcodes, like CI's, build the material fallback only.
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.contentView = content
            return glass
        }
        #endif
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        effect.addSubview(content)
        content.frame = effect.bounds
        content.autoresizingMask = [.width, .height]
        return effect
    }
}

/// View that reports when the pointer enters or leaves it (for hover panels).
final class HoverView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    var onClick: (() -> Void)?
    /// Fill so the pointer registers (fully transparent pixels pass events through).
    /// Black is invisible over the notch, which is black hardware.
    var fill: NSColor = NSColor.black.withAlphaComponent(1 / 255)

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
    override func mouseDown(with event: NSEvent) { onClick?() }

    // MARK: Files dragged in

    /// Whether something that can be parked is being held over it.
    var onDrag: ((Bool) -> Void)?
    var onDrop: ((NSPasteboard) -> Void)? {
        didSet {
            let types = [.fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
            if onDrop == nil { unregisterDraggedTypes() } else { registerForDraggedTypes(types) }
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // What comes from the shelf itself is on its way out.
        guard onDrop != nil, !(sender.draggingSource is ShelfCell) else { return [] }
        onDrag?(true)
        return Self.operation(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDrop == nil || sender.draggingSource is ShelfCell ? [] : Self.operation(sender)
    }

    /// Never a move: the file stays where it is.
    private static func operation(_ sender: NSDraggingInfo) -> NSDragOperation {
        [.copy, .link, .generic].first { sender.draggingSourceOperationMask.contains($0) } ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { onDrag?(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDrop?(sender.draggingPasteboard)
        onDrag?(false)
        return true
    }
}

/// A small glass bubble with a message, shown below a point and dismissed after a few seconds.
@MainActor
final class HintBubble {
    private let panel = BarPanel(level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2))
    private var hideTask: Task<Void, Never>?

    func show(_ message: String, below point: NSPoint, on screen: NSScreen) {
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = .labelColor
        label.preferredMaxLayoutWidth = 280
        let size = label.fittingSize
        let padding = NSSize(width: 14, height: 9)
        let frameSize = NSSize(width: size.width + padding.width * 2, height: size.height + padding.height * 2)
        let content = NSView(frame: NSRect(origin: .zero, size: frameSize))
        label.frame = NSRect(x: padding.width, y: padding.height, width: size.width, height: size.height)
        content.addSubview(label)
        let glass = GlassBackground.make(cornerRadius: 12, content: content)
        glass.frame = content.frame
        panel.contentView = glass
        panel.hasShadow = true
        var origin = NSPoint(x: point.x - frameSize.width / 2, y: point.y - frameSize.height - 6)
        origin.x = min(max(origin.x, screen.frame.minX + 8), screen.frame.maxX - frameSize.width - 8)
        panel.setFrame(NSRect(origin: origin, size: frameSize), display: true)
        panel.showOnActiveSpace()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.panel.orderOut(nil)
        }
    }
}
