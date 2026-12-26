import AppKit
import WingbarCore

/// Screenshots under the notch: each new one shows there for a moment, and
/// resting the pointer on the notch opens the recent ones.
@MainActor
final class ShelfController: ShelfTileDelegate {
    private enum Mode { case closed, peek, open }

    private let watcher: ScreenshotWatcher
    private let notchPanel = BarPanel(level: .statusBar)
    private let panel = BarPanel(level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
    private var prefs = WingPreferences()
    private var isOn = false
    private var mode = Mode.closed
    private var isPinned = false
    private var isDragging = false
    private var pointerInNotch = false
    private var pointerInPanel = false
    /// The one pending open or close.
    private var pending: Task<Void, Never>?
    private var clickMonitor: Any?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// The self-check draws out of sight and leaves the real clipboard alone.
    private let isCheck: Bool
    private var board: NSPasteboard { isCheck ? NSPasteboard(name: .init("wingbar-check")) : .general }

    init(checking folder: URL? = nil) {
        isCheck = folder != nil
        watcher = ScreenshotWatcher(folder: folder)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = false
        watcher.onChange = { [weak self] in self?.listChanged() }
        watcher.onNew = { [weak self] in self?.arrived($0) }
    }

    func apply(_ new: WingPreferences) {
        let wasOn = isOn, savedAtOnce = isOn && prefs.screenshotSavesAtOnce
        prefs = new
        isOn = new.screenshotShelf
        let savesAtOnce = isOn && new.screenshotSavesAtOnce
        if savesAtOnce || savedAtOnce, savesAtOnce != savedAtOnce { SystemScreenshots.setSavesAtOnce(savesAtOnce) }
        guard isOn != wasOn else { return }
        if isOn {
            watcher.start()
            observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)
            placeNotchPanel()
        } else {
            watcher.stop()
            observers.forEach { $0.removeObserver($1) }
            observers = []
            close()
            notchPanel.orderOut(nil)
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.notchPanel.spaceChanged()
                self.placeNotchPanel()
            }
        }))
    }

    // MARK: - Where it sits

    private struct Place { var screen: NSScreen; var midX: CGFloat; var top: CGFloat; var notch: ClosedRange<CGFloat>? }

    /// Below the notch, or below the middle of the menu bar on a display without one.
    private func place() -> Place? {
        guard let screen = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil }) ?? NSScreen.screens.first else { return nil }
        let notch = NotchGeometry(screenFrame: screen.frame, leftArea: screen.auxiliaryTopLeftArea, rightArea: screen.auxiliaryTopRightArea).notchSpan
        // The menu bar is a little taller than the notch; the shelf joins the notch itself.
        let bar = notch != nil ? screen.safeAreaInsets.top : screen.frame.maxY - screen.visibleFrame.maxY
        return Place(screen: screen, midX: notch.map { ($0.lowerBound + $0.upperBound) / 2 } ?? screen.frame.midX, top: screen.frame.maxY - bar, notch: notch)
    }

    private func placeNotchPanel() {
        guard isOn, !isCheck, let place = place(), let notch = place.notch else { return notchPanel.orderOut(nil) }
        let height = max(place.screen.safeAreaInsets.top, 24)
        let frame = NSRect(x: notch.lowerBound, y: place.screen.frame.maxY - height, width: notch.upperBound - notch.lowerBound, height: height)
        if notchPanel.frame != frame || notchPanel.contentView as? HoverView == nil {
            let view = HoverView(frame: NSRect(origin: .zero, size: frame.size))
            view.onEnter = { [weak self] in self?.notchEntered() }
            view.onExit = { [weak self] in
                self?.pointerInNotch = false
                self?.closeSoon()
            }
            view.onClick = { [weak self] in self?.toggle() }
            notchPanel.contentView = view
            notchPanel.setFrame(frame, display: false)
        }
        notchPanel.showOnActiveSpace()
    }

    // MARK: - Opening and closing

    private func notchEntered() {
        pointerInNotch = true
        pending?.cancel()
        guard mode != .open else { return }
        let delay = max(prefs.notchHoverDelay, 0.1)
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.pointerInNotch else { return }
            self.open()
        }
    }

    func toggle() { if mode == .open { close() } else { open() } }

    func open() {
        guard isOn, let place = place() else { return }
        pending?.cancel()
        watcher.checkFolder()
        let shots = watcher.screenshots
        let size = ShelfView.size(for: shots.count, in: place.screen.frame.width)
        let view = ShelfView(shots: shots, size: size, isPinned: isPinned, delegate: self,
                             onPin: { [weak self] in self?.togglePin() },
                             onFolder: { [weak self] in self?.openFolder() })
        show(view, size: size, at: place, mode: .open)
        watchClicks()
    }

    private func arrived(_ shots: [Screenshot]) {
        let isCopied = prefs.screenshotCopies && ScreenshotClipboard.copy(shots[0].url, to: board)
        guard prefs.screenshotPeek > 0, mode != .open, !isDragging, let place = place() else { return }
        show(PeekView(shot: shots[0], isCopied: isCopied, delegate: self), size: PeekView.size, at: place, mode: .peek)
        closeSoon(after: prefs.screenshotPeek)
    }

    private func listChanged() {
        guard mode == .open, let shelf = shelfView else { return }
        shelf.update(watcher.screenshots)
    }

    /// For the self-check.
    var state: (mode: String, content: NSView?) { ("\(mode)", panel.contentView) }

    private var body: NotchShape? { panel.contentView?.subviews.first as? NotchShape }
    private var shelfView: ShelfView? { body?.subviews.first as? ShelfView }

    private func show(_ content: NSView, size: NSSize, at place: Place, mode: Mode) {
        let wasClosed = self.mode == .closed
        self.mode = mode
        pointerInPanel = false
        // The corners that curve out at the top need room on each side.
        let whole = NSSize(width: size.width + NotchShape.flare * 2, height: size.height)
        let hover = HoverView(frame: NSRect(origin: .zero, size: whole))
        hover.fill = .clear
        hover.onEnter = { [weak self] in
            self?.pointerInPanel = true
            self?.pending?.cancel()
        }
        hover.onExit = { [weak self] in
            self?.pointerInPanel = false
            self?.closeSoon()
        }
        hover.wantsLayer = true
        content.frame = NSRect(x: NotchShape.flare, y: 0, width: size.width, height: size.height)
        content.wantsLayer = true
        let body = NotchShape(size: whole, content: content)
        hover.addSubview(body)

        let screen = place.screen.frame
        let x = isCheck ? -20_000 : min(max(place.midX - whole.width / 2, screen.minX), screen.maxX - whole.width)
        // From the notch, or from the small preview when that's what is showing.
        let start = wasClosed ? Self.folded(place) : panel.frame.size
        panel.contentView = hover
        panel.setFrame(NSRect(x: x, y: place.top - whole.height, width: whole.width, height: whole.height), display: true)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        panel.spaceChanged()
        panel.showOnActiveSpace()
        body.grow(from: start)
        (content as? ShelfContent)?.animateIn()
    }

    private static func folded(_ place: Place) -> NSSize {
        NSSize(width: (place.notch.map { $0.upperBound - $0.lowerBound } ?? 180) + NotchShape.flare * 2, height: 1)
    }

    private func closeSoon(after delay: Double = 0.45) {
        pending?.cancel()
        guard mode != .closed else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.pointerInPanel, !self.pointerInNotch, !self.isDragging else { return }
            if self.mode == .open, self.isPinned { return }
            self.close()
        }
    }

    func close() {
        pending?.cancel()
        guard mode != .closed else { return }
        mode = .closed
        isPinned = false
        pointerInPanel = false
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        // Already out of sight after a drop: nothing to fold away.
        guard let body, panel.alphaValue > 0, let place = place() else { return putAway() }
        panel.ignoresMouseEvents = true
        body.shrink(to: Self.folded(place)) { [weak self, weak body] in
            // Unless it opened again meanwhile.
            if let self, self.mode == .closed, self.body === body { self.putAway() }
        }
    }

    /// The pictures go with the view; hand the memory back too.
    private func putAway() {
        panel.orderOut(nil)
        panel.contentView = nil
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.mode == .closed { malloc_zone_pressure_relief(nil, 0) }
        }
    }

    /// Clicking anywhere else closes the shelf, unless it's pinned.
    private func watchClicks() {
        guard clickMonitor == nil, !isCheck else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPinned, !self.isDragging else { return }
                self.close()
            }
        }
    }

    private func togglePin() {
        isPinned.toggle()
        shelfView?.setPinned(isPinned)
    }

    private func openFolder() {
        NSWorkspace.shared.open(watcher.folder)
        if !isPinned { close() }
    }

    // MARK: - What a tile asks for

    func shelfCopy(_ shot: Screenshot) -> Bool { ScreenshotClipboard.copy(shot.url, to: board) }

    func shelfMarkUp(_ shot: Screenshot) {
        guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else { return }
        NSWorkspace.shared.open([shot.url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        if !isPinned { close() }
    }

    /// To the Trash, so it can be put back.
    func shelfTrash(_ shot: Screenshot) {
        NSWorkspace.shared.recycle([shot.url]) { _, _ in }
        if mode == .peek { close() }
    }

    func shelfDragBegan() {
        isDragging = true
        pending?.cancel()
    }

    /// Out of the shelf's way once the pointer leaves it, so anything below can take the drop.
    func shelfDragMoved(to point: NSPoint) {
        guard isDragging, !isPinned, panel.alphaValue > 0, !panel.frame.insetBy(dx: -4, dy: -4).contains(point) else { return }
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
    }

    func shelfDragEnded(dropped: Bool) {
        isDragging = false
        panel.ignoresMouseEvents = false
        pointerInPanel = panel.frame.contains(NSEvent.mouseLocation)
        if isPinned { return }
        if dropped { return close() }
        // Let go over nothing: it comes back for another try.
        panel.alphaValue = 1
        closeSoon(after: 1.5)
    }
}
