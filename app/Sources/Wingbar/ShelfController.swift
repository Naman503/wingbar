import AppKit
import WingbarCore

/// The shelf under the notch: each new screenshot shows there for a moment, and
/// resting the pointer on the notch opens it. Files dragged to the notch are kept.
@MainActor
final class ShelfController: ShelfHost {
    private enum Mode { case closed, peek, open }

    private let watcher: ScreenshotWatcher
    let clipboard: ClipboardWatcher
    let parked: ParkedFiles
    let preview = ShelfPreview()
    let mac: MacMonitor
    /// No warning before this; pushed back by each one, and further by "Not now".
    private var quietUntil = Date.distantPast
    private var downloads = ShelfContents.Downloads.loading
    private var following: Task<Void, Never>?
    private var tab = ShelfTab.shots
    private var closedAt = Date.distantPast
    private let downloadsFolder: URL
    private var notchPanel = BarPanel(level: .statusBar)
    /// A new one each time the shelf appears, so one that got stuck can't stay stuck.
    private var panel = ShelfController.newPanel()
    private var checking: Task<Void, Never>?
    private var notchChecking: Task<Void, Never>?
    /// How often a panel had to be replaced (for the self-check).
    private(set) var repairs = 0
    private var prefs = WingPreferences()
    private var isOn = false
    private var mode = Mode.closed
    private var isPinned = false
    private var isDragging = false
    /// Files from elsewhere are held over the notch or the shelf.
    private var isDropping = false
    private var pointerInNotch = false
    private var pointerInPanel = false
    /// The one pending open or close.
    private var pending: Task<Void, Never>?
    private var preparing: Task<Void, Never>?
    private var forgetting: Task<Void, Never>?
    private var clickMonitor: Any?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// The self-check draws out of sight and leaves the real clipboard alone.
    private let isCheck: Bool
    private var board: NSPasteboard { isCheck ? NSPasteboard(name: .init("wingbar-check")) : .general }

    init(checking folder: URL? = nil) {
        isCheck = folder != nil
        watcher = ScreenshotWatcher(folder: folder)
        clipboard = ClipboardWatcher(board: folder == nil ? .general : NSPasteboard(name: .init("wingbar-check")), vault: folder == nil ? TextVault() : nil)
        parked = ParkedFiles(key: folder == nil ? "parkedFiles" : nil)
        mac = MacMonitor(defaults: folder == nil ? .standard : nil)
        downloadsFolder = folder?.appendingPathComponent("downloads", isDirectory: true)
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        watcher.onChange = { [weak self] in self?.listChanged() }
        clipboard.onChange = { [weak self] in self?.listChanged() }
        parked.onChange = { [weak self] in self?.listChanged() }
        mac.onChange = { [weak self] in self?.listChanged() }
        mac.onPressure = { [weak self] in self?.pressed($0) }
        watcher.onNew = { [weak self] in self?.arrived($0) }
    }

    private static func newPanel() -> BarPanel {
        let panel = BarPanel(level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = false
        // The buttons say what they do, though Wingbar is never the front app.
        panel.allowsToolTipsWhenApplicationIsInactive = true
        return panel
    }

    func apply(_ new: WingPreferences) {
        let wasWarning = isOn && prefs.shelfMac && prefs.shelfMacWarns
        let wasOn = isOn, savedAtOnce = isOn && prefs.screenshotSavesAtOnce
        prefs = new
        isOn = new.screenshotShelf
        let savesAtOnce = isOn && new.screenshotSavesAtOnce
        if savesAtOnce || savedAtOnce, savesAtOnce != savedAtOnce { SystemScreenshots.setSavesAtOnce(savesAtOnce) }
        if isOn, new.shelfTexts { clipboard.start() } else { clipboard.stop() }
        // Warns only about what happens from now on, not about how things already are.
        if isOn, new.shelfMac, new.shelfMacWarns, !wasWarning { quietUntil = Date().addingTimeInterval(60) }
        mac.watchPressure(isOn && new.shelfMac && new.shelfMacWarns && !isCheck)
        guard isOn != wasOn else { return placeNotchPanel() }
        if isOn {
            watcher.start()
            observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
            observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification)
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
                self.watcher.checkFolder()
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
        if let view = notchPanel.contentView as? HoverView, (view.onDrop != nil) != prefs.shelfParking { takeDrops(view) }
        notchPanel.showOnActiveSpace()
        checkNotchPanel()
    }

    /// Without it, resting on the notch does nothing: make sure it's really there.
    private func checkNotchPanel() {
        notchChecking?.cancel()
        notchChecking = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.7))
            guard !Task.isCancelled, let self, self.isOn, self.place()?.notch != nil, !self.notchPanel.isReallyShown else { return }
            self.repairs += 1
            Diag.log("shelf.log", "the notch's panel wasn't on screen (AppKit: visible \(self.notchPanel.isVisible), on this Space \(self.notchPanel.isOnActiveSpace)); replaced")
            let old = self.notchPanel
            self.notchPanel = BarPanel(level: .statusBar)
            old.orderOut(nil)
            old.contentView = nil
            self.pointerInNotch = false
            self.placeNotchPanel()
        }
    }

    /// Asks the window server whether the shelf is really on screen, a few times
    /// while it settles, and moves it to a new panel if it isn't.
    private func checkPanel() {
        checking?.cancel()
        checking = Task { [weak self] in
            for wait in [0.1, 0.3, 0.8] {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self, self.mode != .closed, self.panel.alphaValue > 0 else { return }
                if self.panel.isReallyShown { continue }
                self.repairs += 1
                Diag.log("shelf.log", "the shelf wasn't on screen (AppKit: visible \(self.panel.isVisible), on this Space \(self.panel.isOnActiveSpace)); replaced")
                let old = self.panel, content = old.contentView, frame = old.frame
                old.contentView = nil
                old.orderOut(nil)
                self.panel = Self.newPanel()
                self.panel.contentView = content
                self.panel.setFrame(frame, display: true)
                self.panel.orderFrontRegardless()
                // The time it was out of sight doesn't count.
                if self.mode == .peek { self.closeSoon(after: max(self.prefs.screenshotPeek, 1)) }
            }
        }
    }

    // MARK: - Opening and closing

    private func notchEntered() {
        pointerInNotch = true
        pending?.cancel()
        guard mode != .open else { return }
        let delay = max(prefs.notchHoverDelay, 0.1)
        // Passing by costs nothing; staying gets the first pictures ready while waiting.
        preparing?.cancel()
        preparing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.06))
            guard !Task.isCancelled, let self, self.pointerInNotch else { return }
            Thumbnail.prepare(self.watcher.screenshots.prefix(6).filter { !$0.isRecording }.map(\.url), filling: ShelfCard.size)
            self.forgetPicturesSoon()
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.pointerInNotch else { return }
            self.open()
        }
    }

    func toggle() { if mode == .open { close() } else { open() } }

    /// `new`: open on this tab; otherwise the one used a moment ago, or the screenshots.
    func open(_ new: ShelfTab? = nil) {
        guard isOn, let place = place() else { return }
        pending?.cancel()
        watcher.checkFolder()
        parked.refresh()
        clipboard.dropOld()
        let tabs = shownTabs
        if let new { tab = new } else if Date().timeIntervalSince(closedAt) > 60 { tab = .shots }
        if !tabs.contains(tab) { tab = .shots }
        follow()
        let size = ShelfView.size(in: place.screen.frame.width)
        let view = ShelfView(contents, tab: tab, tabs: tabs, size: size, isPinned: isPinned, host: self, monitor: mac,
                             onTab: { [weak self] in self?.chose($0) },
                             onPin: { [weak self] in self?.togglePin() },
                             onFolder: { [weak self] in self?.openFolder() },
                             onSettings: { [weak self] in self?.openSettings(for: $0) })
        show(view, size: size, at: place, mode: .open)
        watchClicks()
    }

    private var shownTabs: [ShelfTab] {
        [.shots] + (prefs.shelfDownloads ? [.downloads] : []) + (prefs.shelfTexts ? [.texts] : []) + (prefs.shelfParking ? [.parked] : []) + (prefs.shelfMac ? [.mac] : [])
    }

    private var contents: ShelfContents {
        ShelfContents(shots: watcher.screenshots, downloads: downloads, texts: clipboard.texts.items, isTextRefused: clipboard.isRefused, parked: parked.files)
    }

    private func chose(_ new: ShelfTab) {
        tab = new
        preview.hide()
        follow()
    }

    /// Reads Downloads only while its tab shows, so macOS asks for access when
    /// the user wants it, and nothing runs otherwise.
    private func follow() {
        following?.cancel()
        if tab == .mac { mac.start() } else { mac.stop() }
        guard tab == .downloads else { return }
        let folder = downloadsFolder
        following = Task { [weak self] in
            while !Task.isCancelled {
                let found = await Task.detached(priority: .userInitiated) { () -> ShelfContents.Downloads in
                    (try? DownloadsFolder.recent(in: folder, limit: 24)).map { .files($0) } ?? .refused
                }.value
                guard !Task.isCancelled, let self else { return }
                if self.downloads != found {
                    self.downloads = found
                    self.listChanged()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func openSettings(for tab: ShelfTab) {
        let pane = tab == .downloads ? "Privacy_FilesAndFolders" : "Privacy_Pasteboard"
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?" + pane) { open(url) }
    }

    private func arrived(_ shots: [Screenshot]) {
        let isCopied = prefs.screenshotCopies && copy(shots[0])
        if !isCheck { Diag.log("shelf.log", "\(shots.count) new, copied \(isCopied), \(Int(Date().timeIntervalSince(shots[0].taken) * 1000)) ms after it was taken; shelf \(mode)") }
        guard prefs.screenshotPeek > 0, mode != .open, !isDragging, let place = place() else { return }
        show(PeekView(shot: shots[0], isCopied: isCopied, host: self), size: PeekView.size, at: place, mode: .peek)
        closeSoon(after: prefs.screenshotPeek)
    }

    // MARK: - Memory running out

    private func pressed(_ new: MemoryPicture.Pressure) {
        if new != .fine { warn() }
    }

    /// At most twice an hour, and never over something the user is doing here.
    private func warn() {
        guard Date() > quietUntil, mode == .closed, !isDragging else { return }
        quietUntil = Date().addingTimeInterval(1800)
        Task { [weak self] in
            guard let use = await self?.mac.largestIdleApp(), let self, self.mode == .closed else { return }
            self.showWarning(use)
        }
    }

    func showWarning(_ use: AppUse) {
        guard let place = place() else { return }
        let view = MemoryWarning(use, onLater: { [weak self] in
            self?.quietUntil = Date().addingTimeInterval(4 * 3600)
            self?.close()
        }, onQuit: { [weak self] in
            self?.mac.quit(use)
            self?.close()
        })
        show(view, size: MemoryWarning.size, at: place, mode: .peek)
        closeSoon(after: 10)
    }

    private func listChanged() {
        guard mode == .open, let shelf = shelfView else { return }
        shelf.update(contents)
    }

    // MARK: - Files dragged in

    private func takeDrops(_ view: HoverView) {
        guard prefs.shelfParking else {
            view.onDrag = nil
            view.onDrop = nil
            return
        }
        view.onDrag = { [weak self] in self?.held($0) }
        view.onDrop = { [weak self] in self?.parked.take($0) }
    }

    /// Holding files over the notch opens the shelf to take them.
    private func held(_ on: Bool) {
        isDropping = on
        pending?.cancel()
        if !on {
            shelfView?.setDropping(false)
            return closeSoon(after: 1.6)
        }
        if mode == .open, let shelf = shelfView {
            shelf.choose(.parked)
        } else {
            open(.parked)
        }
        shelfView?.setDropping(true)
    }

    /// For the self-check.
    var state: (mode: String, content: NSView?) { ("\(mode)", panel.contentView) }
    var isReallyShown: Bool { panel.isReallyShown }
    var shownSize: NSSize { body?.shownSize ?? .zero }
    func losePanel() { panel.orderOut(nil) }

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
        takeDrops(hover)
        hover.wantsLayer = true
        content.frame = NSRect(x: NotchShape.flare, y: 0, width: size.width, height: size.height)
        content.wantsLayer = true
        let body = NotchShape(size: whole, content: content)
        hover.addSubview(body)

        let screen = place.screen.frame
        let x = isCheck ? -20_000 : min(max(place.midX - whole.width / 2, screen.minX), screen.maxX - whole.width)
        // From the notch, or from the small preview when that's what is showing.
        // Opened again while still folding away, it goes on from there.
        let folded = Self.folded(place)
        let left = wasClosed ? self.body?.shownSize : nil
        let start = !wasClosed ? panel.frame.size : left.map { NSSize(width: max($0.width, folded.width), height: max($0.height, 1)) } ?? folded
        if wasClosed {
            panel.orderOut(nil)
            panel.contentView = nil
            panel = Self.newPanel()
        }
        panel.contentView = hover
        panel.setFrame(NSRect(x: x, y: place.top - whole.height, width: whole.width, height: whole.height), display: true)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        panel.showOnActiveSpace()
        checkPanel()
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
            guard !Task.isCancelled, let self, !self.pointerInPanel, !self.pointerInNotch, !self.isDragging, !self.isDropping else { return }
            if self.mode == .open, self.isPinned { return }
            self.close()
        }
    }

    func close() {
        pending?.cancel()
        guard mode != .closed else { return }
        mode = .closed
        isPinned = false
        isDropping = false
        pointerInPanel = false
        closedAt = Date()
        following?.cancel()
        mac.stop()
        preview.hide()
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
        forgetPicturesSoon()
    }

    /// Kept a little while for the next look, then the memory goes back.
    private func forgetPicturesSoon() {
        forgetting?.cancel()
        forgetting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, self.mode == .closed else { return }
            Thumbnail.forgetAll()
            malloc_zone_pressure_relief(nil, 0)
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
        NSWorkspace.shared.open(tab == .downloads ? downloadsFolder : watcher.folder)
        if !isPinned { close() }
    }

    // MARK: - What the things on it ask for

    /// The picture itself; a recording goes as a file.
    func copy(_ shot: Screenshot) -> Bool {
        shot.isRecording ? copyFiles([shot.url]) : ScreenshotClipboard.copy(shot.url, to: board)
    }

    func copyFiles(_ urls: [URL]) -> Bool {
        board.clearContents()
        return board.writeObjects(urls as [NSURL])
    }

    func copyText(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    func forget(_ text: String) { clipboard.forget(text) }
    func forgetTexts() { clipboard.forget(nil) }
    func unpark(_ files: [ParkedFile]) { parked.remove(files) }

    func readText(in shot: Screenshot, done: @escaping @MainActor (Bool) -> Void) {
        Task { [weak self] in
            let text = await PictureReader.read(shot.url)?.text ?? ""
            if !text.isEmpty { self?.copyText(text) }
            done(!text.isEmpty)
        }
    }

    func hideDetails(in shot: Screenshot) {
        close()
        HideEditor.show(shot)
    }

    func rest(on shot: Screenshot?) {
        guard prefs.shelfPreview, mode == .open || shot == nil, let place = place() else { return }
        preview.rest(on: isDragging ? nil : shot, below: panel.frame, screen: place.screen.visibleFrame)
    }

    func markUp(_ shot: Screenshot) {
        guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else { return }
        NSWorkspace.shared.open([shot.url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        if !isPinned { close() }
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
        if !isPinned { close() }
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        if !isPinned { close() }
    }

    /// To the Trash, so it can be put back.
    func trash(_ shot: Screenshot) {
        NSWorkspace.shared.recycle([shot.url]) { _, _ in }
        preview.hide()
        if mode == .peek { close() }
    }

    func dragBegan() {
        isDragging = true
        pending?.cancel()
        preview.hide()
    }

    /// Out of the shelf's way once the pointer leaves it, so anything below can take the drop.
    func dragMoved(to point: NSPoint) {
        guard isDragging, !isPinned, panel.alphaValue > 0, !panel.frame.insetBy(dx: -4, dy: -4).contains(point) else { return }
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
    }

    func dragEnded(dropped: Bool) {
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
