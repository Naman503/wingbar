import AppKit
import Combine
import QuartzCore
import WingbarCore

/// Shows the icons macOS isn't drawing (under the notch, parked, or behind
/// Wingbar's collapsed divider) in the free menu bar space left of the notch,
/// with an overflow bar for whatever doesn't fit, and opens them on click.
@MainActor
final class LeftWingController {
    private let sections: SectionController
    private let store = WingStore.shared
    private let images = ItemImageCache()
    private let hint = HintBubble()
    private let mover = MoveEngine()
    /// True while an icon is moved into view; auto-hide waits for it.
    private(set) var isRevealing = false

    /// Two Left Wings: one that stays on the desktop (so it's already there,
    /// drawn, when you swipe back, exactly like the native icons) and one for
    /// revealing the bar in a full-screen app. `wingPanel` is the one in use.
    private let desktopWing = BarPanel(level: .statusBar, desktopsOnly: true)
    private var fullScreenWing = BarPanel(level: .statusBar, ownSpaceOnly: true)
    private var wingPanel: BarPanel { autoHiding ? fullScreenWing : desktopWing }
    private let notchPanel = BarPanel(level: .statusBar)
    /// Draws icons macOS leaves undrawn in their own slot right of the notch
    /// (it skips the first slot past the notch when it's too close), so the
    /// right side has no hole.
    private let desktopGap = BarPanel(level: .statusBar, desktopsOnly: true)
    private var fullScreenGap = BarPanel(level: .statusBar, ownSpaceOnly: true)
    private var gapPanel: BarPanel { autoHiding ? fullScreenGap : desktopGap }
    private var signatures: [ObjectIdentifier: String] = [:]
    private let overflowPanel = BarPanel(level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1))

    private var scan = ScanResult()
    /// Items Wingbar shows (not drawn by macOS, not ruled out), in display order.
    private(set) var hiddenItems: [MenuBarItem] = []
    private var overflowKinds: [WingEntry.Kind] = []
    private var appMenusMaxX: CGFloat?
    private var menuBarVisible = true
    /// While set (and in the future), redraws wait: an app on another Space is
    /// being switched to and the Space change hasn't arrived yet.

    /// The menu bar hides itself (full-screen app, or auto-hide is on).
    private var autoHiding = false
    /// Watches for the pointer reaching the top while the bar hides itself.
    private var topMonitor: Any?
    /// Checks 10× a second whether the bar slid down, while the pointer is up there.
    private var revealTimer: Timer?
    private var lastWingLog = ""
    private var monochromeIcons = [pid_t: NSImage]()
    private var colorIcons = [pid_t: NSImage]()
    /// What rebuild/setUpNotchPanel decided; the panels must match on every Space.
    private var notchShouldShow = false
    /// What the Left Wing's views were last built from; unchanged means no rebuild.
    /// Icons seen hidden once but not yet confirmed by a second scan. A scan taken
    /// while the menu bar is still sliding in or a Space is still switching reports
    /// nearly every icon as not drawn; confirming keeps those out of the Left Wing.
    private var unconfirmedHidden = Set<String>()
    /// Icons that one scan said left the Left Wing; gone once a second scan agrees.
    private var unconfirmedGone = Set<String>()
    /// Where the Left Wing sits when shown (slide animations start/end here).
    private var wingFrame = NSRect.zero
    /// When the pointer left the slid-down area in a full-screen app. macOS then
    /// slides the bar away, but reports its icons as drawn until it's gone, so
    /// the Left Wing leaves at this moment instead of trailing behind.
    private var pointerLeftAt: Date?
    /// The slid-down area's height for the current reveal (bar + app toolbar).
    private var revealedHeight: CGFloat = 40
    /// Increases with every scan started; older scans finishing late are ignored.
    private var scanGeneration = 0
    private var appliedGeneration = 0

    private var tickTimer: Timer?
    private var scanTimer: Timer?
    private var imageTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var hoverTask: Task<Void, Never>?
    private var overflowAnchor: OverflowAnchor?
    private var pointerInOverflow = false
    private var pointerInNotch = false
    private var clickMonitor: Any?
    var openSettings: (() -> Void)?
    /// Moves a real icon to a side of Wingbar's line, before another icon (the Arranger does it).
    var placeItem: ((_ id: String, _ side: Arranger.Side, _ before: String?) -> Void)?
    /// Whether the Arranger is moving icons right now.
    var isArranging: () -> Bool = { false }
    /// Icons on the bar in the previous scan, to tell a relaunched app's icon
    /// (absent before) from one the user ⌘-dragged across the line (present before).
    private var lastPresentIDs = Set<String>()
    /// Side changes until then are Wingbar's own doing (restoring, revealing).
    private var ownMovesUntil = Date.distantPast
    /// A Left Wing icon is being ⌘-dragged: keep the Left Wing up meanwhile.
    private var isDraggingIcon = false
    /// A ⌘-drag made in full screen, done once back on a desktop (Wingbar never
    /// moves icons while a full-screen app is in front).
    private var pendingPlacement: (id: String, side: Arranger.Side, before: String?)?

    private enum OverflowAnchor: Equatable {
        case notch
        case button(NSRect)
        case group(UUID, NSRect)
    }

    init(sections: SectionController) {
        self.sections = sections
    }

    var prefs: WingPreferences { store.prefs }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        // The front app's menu width arrives in the background; lay out again then.
        MenuBarState.onMenusMaxXChange = { [weak self] in self?.tick() }
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick(menus: true)
                // Icons rarely change on an app switch; scan at most every 2 s for them.
                if Date().timeIntervalSince(self.lastActivationScan) > 2 {
                    self.lastActivationScan = Date()
                    self.rescan()
                }
            }
        }
        // A launching app makes its icon a moment later; a quitting one takes it away.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    if let pid {
                        MenuBarScanner.forget(pid)
                        self?.monochromeIcons[pid] = nil
                        self?.colorIcons[pid] = nil
                    }
                    self?.rescan(after: .seconds(1.5))
                    self?.rescan(after: .seconds(5))
                }
            }
        }
        center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Backup only, when the window server's own signal isn't available.
                guard let self, !self.windowServerSpaces else { return }
                self.spaceDidChange(source: "workspace")
            }
        }
        // Straight from the window server: the Space change the instant it happens,
        // and a heads-up ~20 ms before a hidden menu bar slides down.
        let events = WindowServerEvents.start { [weak self] event in
            guard let self else { return }
            switch event {
            case .activeSpaceChanged: self.spaceDidChange(source: "window server")
            case .menuBarWillShow: self.menuBarWillShow()
            case .barWindowShown: self.barWindowShown()
            case .barWindowHidden: self.barWindowHidden()
            }
        }
        windowServerSpaces = events.contains(.activeSpaceChanged)
        barEvents = events.contains(.barWindowShown) && events.contains(.barWindowHidden)
        Diag.log("wing.log", "window server events: \(events.isEmpty ? "unavailable, using timers" : events.map { "\($0)" }.joined(separator: ", "))")
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rescan() }
        }
        Permissions.shared.screenRecordingAllowed = store.prefs.screenRecordingEnabled
        store.$prefs.dropFirst().receive(on: RunLoop.main).sink { [weak self] prefs in
            MainActor.assumeIsolated {
                guard let self else { return }
                let old = self.lastPrefs
                self.lastPrefs = prefs
                self.restartImageTimer()
                if old.scanInterval != prefs.scanInterval { self.restartScanTimer() }
                if old.watchedItems != prefs.watchedItems || old.mayCapture != prefs.mayCapture { self.restartWatchTimer() }
                if old.visibility != prefs.visibility { self.updateHoverMonitor() }
                Permissions.shared.screenRecordingAllowed = prefs.screenRecordingEnabled
                if old.iconPictures != prefs.iconPictures || old.liveItems != prefs.liveItems
                    || old.screenRecordingEnabled != prefs.screenRecordingEnabled { self.rescan() }
                self.rebuild()
                self.setUpNotchPanel()
            }
        }.store(in: &cancellables)

        for (name, pause) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
                              (NSWorkspace.sessionDidResignActiveNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setPaused(pause) }
            }
        }
        // Screen locked: nothing to show until it's unlocked.
        for (name, pause) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setPaused(pause) }
            }
        }
        startTicking()
        restartScanTimer()
        restartImageTimer()
        restartWatchTimer()
        updateHoverMonitor()
        setUpNotchPanel()
        tick()
        rescan()
    }

    /// Called when the hidden section opens or closes; items move a moment later.
    func sectionsChanged() {
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            rescan()
        }
    }

    // MARK: - Refresh

    private lazy var lastPrefs = prefs
    private var hoverMonitors: [Any] = []
    private var pointerOnBar = false

    /// Full item scan; items appear, disappear and move as apps launch and quit.
    /// Scans in a row that found the bar unchanged; after a few, scans slow down
    /// (any change, or an app launching, quitting or activating, brings them back).
    private var quietScans = 0
    private var lastScanSignature = ""
    /// The bar is hidden in full screen: its icons all read as "not drawn", so a
    /// scan now would ask every app and then be thrown away. It's made up for once
    /// the bar shows.
    private var isBarAway: Bool { autoHiding && !menuBarVisible && appliedGeneration > 0 }
    private var missedScan = false
    /// Display asleep or user switched away: nothing to watch.
    private var paused = false

    private func restartScanTimer() {
        scanTimer?.invalidate()
        guard !paused else { return }
        let base = max(prefs.scanInterval, 1)
        let interval = quietScans >= 4 ? base * 2 : base
        scanTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isRevealing, !self.isBarAway { self.rescan() } else if self.isBarAway { self.missedScan = true }
                self.restartScanTimer()
            }
        }
        scanTimer?.tolerance = interval * 0.2
    }

    /// Looks at the app menu width and the menu bar now and then. The window server
    /// says at once when the bar or the Space changes, so this is only a backup;
    /// without those signals it has to look every second.
    private func startTicking() {
        let hasSignals = windowServerSpaces && barEvents
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: hasSignals ? 3 : 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tickTimer?.tolerance = hasSignals ? 1 : 0.25 // lets macOS batch wake-ups with other timers
    }

    /// Stops all polling while the displays sleep or the session is inactive.
    private func setPaused(_ pause: Bool) {
        guard pause != paused else { return }
        paused = pause
        applyVisibility()
        if pause {
            tickTimer?.invalidate()
            scanTimer?.invalidate()
            watchTimer?.invalidate()
            stopRevealTimer()
        } else {
            startTicking()
            quietScans = 0
            restartScanTimer()
            restartWatchTimer()
            tick()
            rescan()
        }
    }

    /// "When the pointer is on the menu bar": watch the pointer and fade the wing in and out.
    private func updateHoverMonitor() {
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors = []
        guard prefs.visibility == .onHover else { return applyVisibility() }
        let handler: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: handler) { hoverMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { handler($0); return $0 }) { hoverMonitors.append(local) }
        pointerMoved()
    }

    private func pointerMoved() {
        guard let bar = sections.icon.button?.window?.frame else { return }
        let onBar = NSEvent.mouseLocation.y >= bar.minY - 2
        guard onBar != pointerOnBar else { return }
        pointerOnBar = onBar
        applyVisibility(fade: true)
    }

    // MARK: - ⌘-drag and remembered layout

    /// A Left Wing icon was ⌘-dragged and dropped at `point`: in the Left Wing it
    /// changes its place there; past the notch it goes to the right side, where dropped.
    private func commandDropped(_ id: String, at point: NSPoint) {
        guard let notch = MenuBarScanner.currentNotch(), let span = notch.notchSpan else { return }
        let lineEdge = sections.hiddenDivider.button?.window?.frame.maxX ?? .infinity
        if point.x >= span.upperBound {
            // Right side: before the first drawn icon right of the drop point.
            let drawn = scan.items.filter { $0.placement == .visible && $0.windowID != nil && $0.id != id }
                .sorted { $0.frame.minX < $1.frame.minX }
            let next = drawn.first { $0.frame.midX > point.x }
            let side: Arranger.Side = (next.map { $0.frame.minX >= lineEdge - 1 } ?? true) ? .menuBar : .leftWing
            requestPlacement(id, side, next?.id)
        } else if point.x < span.lowerBound {
            // Within the Left Wing: before the icon now right of the drop point.
            let wing = WingOrdering.sorted(hiddenItems, by: prefs).filter { $0.id != id && $0.windowID != nil }
            let slots = wingPanel.contentView?.subviews.compactMap { $0 as? WingButton } ?? []
            let next = wing.first { other in
                guard let button = slots.first(where: { $0.identifier?.rawValue == other.id }) else { return false }
                return screenRect(of: button).midX > point.x
            }
            requestPlacement(id, .leftWing, next?.id)
        }
    }

    private func requestPlacement(_ id: String, _ side: Arranger.Side, _ before: String?) {
        if autoHiding {
            pendingPlacement = (id, side, before)
            let name = item(id).map(hintName) ?? "That icon"
            if let notch = MenuBarScanner.currentNotch(), let span = notch.notchSpan, let screen = NSScreen.screens.first {
                hint.show("\(name) moves there when you leave full screen.",
                          below: NSPoint(x: (span.lowerBound + span.upperBound) / 2, y: hintAnchorY), on: screen)
            }
            return
        }
        ownMovesUntil = Date().addingTimeInterval(8)
        placeItem?(id, side, before)
    }

    /// Keeps icons where the user arranged them. An app that quits and reopens
    /// gets its icon back on its saved side (next to its saved neighbour); an icon
    /// the user ⌘-drags across the line natively becomes the new saved choice.
    private func reconcileLayout(with result: ScanResult) {
        let lineEdge = sections.hiddenDivider.button?.window?.frame.maxX ?? .infinity
        let onBar = result.items.filter { $0.windowID != nil && $0.placement != .parked }.sorted { $0.frame.minX < $1.frame.minX }
        let present = Set(onBar.map(\.id))
        defer { lastPresentIDs = present }
        let current = onBar.filter { $0.frame.minX < lineEdge - 1 }.map(\.id) + [WingPreferences.line]
            + onBar.filter { $0.frame.minX >= lineEdge - 1 }.map(\.id)
        var layout = prefs.savedLayout
        if layout.isEmpty {
            store.prefs.savedLayout = current
            return
        }
        // Never move icons while a full-screen app is in front (the bar is only peeking).
        guard menuBarVisible, !autoHiding, !isRevealing, !isArranging(), Date() > ownMovesUntil, !MoveEngine.isPostingEvents else { return }
        if let pending = pendingPlacement {
            pendingPlacement = nil
            requestPlacement(pending.id, pending.side, pending.before)
            return
        }

        var layoutChanged = false
        for item in onBar {
            let isLeft = item.frame.minX < lineEdge - 1
            guard let savedLeft = prefs.savedSideIsLeft(item.id) else {
                // New icon: remember it where it appeared.
                layout.insert(item.id, at: isLeft ? (layout.firstIndex(of: WingPreferences.line) ?? 0) : layout.count)
                layoutChanged = true
                continue
            }
            guard savedLeft != isLeft else { continue }
            if lastPresentIDs.contains(item.id) {
                // The user moved it across the line: that's the new choice.
                layout.removeAll { $0 == item.id }
                let line = layout.firstIndex(of: WingPreferences.line) ?? 0
                layout.insert(item.id, at: isLeft ? line : line + 1)
                layoutChanged = true
            } else {
                // Came back (app relaunched) on the wrong side: put it back, next to its
                // saved right-hand neighbour if that's still there. One at a time.
                let side: Arranger.Side = savedLeft ? .leftWing : .menuBar
                let after = layout.drop(while: { $0 != item.id }).dropFirst()
                let neighbour = after.first { id in
                    id != WingPreferences.line && present.contains(id) && prefs.savedSideIsLeft(id) == savedLeft
                }
                Diag.log("wing.log", "\(item.displayName) came back on the \(isLeft ? "left" : "right"); moving it to its saved side")
                ownMovesUntil = Date().addingTimeInterval(8)
                placeItem?(item.id, side, neighbour)
                break
            }
        }
        if layoutChanged { store.prefs.savedLayout = layout }
        _ = current
    }

    // MARK: - Showing and hiding (one state, applied on every signal)
    //
    // Two facts decide everything: is this Space full screen (`autoHiding`), and
    // is the menu bar drawn right now (`menuBarVisible`). Both Left Wings (the
    // desktop one and the full-screen one) always hold the current icons, so
    // showing one is only ever "make it visible". `applyVisibility` sets every
    // panel's target from those facts; it's safe to call any number of times.

    /// Opacity each panel is heading for, so repeated calls change nothing.
    private var targets: [ObjectIdentifier: CGFloat] = [:]
    /// The Left Wing has icons to show (a layout with room), and the gap filler too.
    private var wingReady = false
    private var gapReady = false

    private func applyVisibility(fade: Bool = false) {
        let barShown = menuBarVisible && !paused && !(autoHiding && pointerLeftAt != nil)
        let wingOn = barShown && wingReady && prefs.leftWingEnabled
        let gapOn = barShown && gapReady && prefs.leftWingEnabled && wingAlpha > 0
        let (activeWing, activeGap) = autoHiding ? (fullScreenWing, fullScreenGap) : (desktopWing, desktopGap)
        let (idleWing, idleGap) = autoHiding ? (desktopWing, desktopGap) : (fullScreenWing, fullScreenGap)
        setAlpha(idleWing, 0, fade: false, keepOnScreen: false)
        setAlpha(idleGap, 0, fade: false, keepOnScreen: false)
        setAlpha(activeWing, wingOn ? wingAlpha : 0, fade: fade, keepOnScreen: wingReady)
        setAlpha(activeGap, gapOn ? wingAlpha : 0, fade: fade, keepOnScreen: gapReady)
        updateRevealWatch()
        if missedScan, !isBarAway, !paused {
            missedScan = false
            rescan(after: .milliseconds(400))
        }
    }

    private func setAlpha(_ panel: BarPanel, _ alpha: CGFloat, fade: Bool, keepOnScreen: Bool) {
        let key = ObjectIdentifier(panel)
        // A see-through panel never takes clicks meant for what's under it.
        panel.ignoresMouseEvents = alpha == 0
        // Keep the panel on screen (invisible when 0): it then stays on its Space,
        // ready, and showing it later is only a change of opacity.
        if (keepOnScreen || alpha > 0), !panel.isVisible {
            panel.alphaValue = 0
            targets[key] = 0
            // The window server draws a newly ordered window for a frame before
            // its transparency applies (a measured ~20 ms flash on arriving in a
            // full-screen app), so put it on screen out of sight first.
            let frame = panel.frame
            panel.setFrameOrigin(NSPoint(x: frame.minX, y: (NSScreen.screens.first?.frame.minY ?? 0) - frame.height - 200))
            panel.orderFrontRegardless()
            if alpha == 0 {
                DispatchQueue.main.async { [weak panel] in panel?.setFrameOrigin(frame.origin) }
            } else {
                panel.setFrameOrigin(frame.origin)
            }
        }
        guard targets[key] != alpha else { return }
        targets[key] = alpha
        // Appearing is always instant: the native icons are there the moment the
        // bar is (a fade-in measured ~95 ms behind them). Leaving can fade.
        if fade, alpha == 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().alphaValue = alpha
            }
        } else {
            // Also cancels a fade still running.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = alpha
            }
            panel.alphaValue = alpha
        }
    }

    private func setAutoHiding(_ hiding: Bool) {
        guard hiding != autoHiding else { return }
        autoHiding = hiding
        // "Pointer left the revealed bar" only means something in full screen.
        pointerLeftAt = nil
        updateRevealWatch()
    }

    // MARK: Spaces

    /// When the last Space change was handled, and what it found, so a second
    /// signal for the same change doesn't redo the work.
    private var lastSpaceChangeAt = Date.distantPast
    private var lastSpaceSource = ""
    private var lastActivationScan = Date.distantPast
    private var lastSpaceHidden = false
    /// Whether the window server's Space signal is working (then the workspace
    /// notification is only a backup).
    private var windowServerSpaces = false
    private var settleTimer: Timer?

    private func spaceDidChange(source: String) {
        // Judge the new Space by what's drawn: final by the time either signal
        // arrives, unlike the front app, which macOS switches a moment later.
        // "Full screen" here means: use the full-screen Left Wing (a full-screen
        // app's Space, or a menu bar that hides itself everywhere). The window
        // server says which kind of Space this is; without it, a bar that isn't
        // drawn on arrival means the same.
        let hiddenHere = UserDefaults.standard.bool(forKey: "_HIHideMenuBar")
            || (MenuBarState.spaceIsFullScreen() ?? !MenuBarState.statusIconsDrawn())
        // The same change reported by both sources: only the backup can repeat one.
        if source != lastSpaceSource, Date().timeIntervalSince(lastSpaceChangeAt) < 0.5, hiddenHere == lastSpaceHidden {
            return tick()
        }
        lastSpaceSource = source
        let started = Date()
        lastSpaceChangeAt = started
        lastSpaceHidden = hiddenHere
        if swipeUntil > started { swipeUntil = started.addingTimeInterval(0.3) }
        for panel in [desktopWing, fullScreenWing, desktopGap, fullScreenGap, notchPanel] { panel.spaceChanged() }
        closeOverflow()
        setAutoHiding(hiddenHere)
        if hiddenHere {
            // A window shown over a full-screen app stays tied to that app's Space,
            // so every full-screen Space gets fresh windows, placed (invisible) and
            // filled right now, before the first reveal.
            replaceFullScreenPanels()
        }
        menuBarVisible = barShowing
        // Arriving in a full-screen app, macOS draws its bar for a frame or two
        // before hiding it. Unless the pointer is up at the top (a real reveal),
        // that isn't the bar showing.
        if hiddenHere, !pointerNearTop { menuBarVisible = false }
        rebuild(fade: false)
        Diag.log("wing.log", "Space changed (\(source)); bar \(hiddenHere ? "hidden" : "showing") here; "
            + "Left Wing \(targets[ObjectIdentifier(wingPanel)] ?? 0 > 0 ? "shown" : "hidden") in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        // Settle quickly instead of waiting for the 1 s check: a desktop whose bar
        // isn't drawn yet, or the bar going away on arrival in full screen.
        settleTimer?.invalidate()
        if hiddenHere {
            let until = Date().addingTimeInterval(0.4)
            settleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self, self.autoHiding, Date() < until else { return timer.invalidate() }
                    // Only a real reveal (pointer at the top) shows it this early.
                    let drawn = self.barShowing && self.pointerNearTop
                    if drawn != self.menuBarVisible { self.setMenuBarVisible(drawn, fade: false) }
                }
            }
        } else if !menuBarVisible {
            let until = Date().addingTimeInterval(2)
            settleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self, !self.menuBarVisible, Date() < until else { return timer.invalidate() }
                    self.tick()
                }
            }
        }
    }

    private func replaceFullScreenPanels() {
        for panel in [fullScreenWing, fullScreenGap] {
            // Transparent first: a window still in the finishing swipe animation
            // stays on screen ~0.5 s after being ordered out, but its opacity
            // applies at once.
            panel.alphaValue = 0
            panel.orderOut(nil)
            signatures[ObjectIdentifier(panel)] = nil
            targets[ObjectIdentifier(panel)] = nil
        }
        fullScreenWing = BarPanel(level: .statusBar, ownSpaceOnly: true)
        fullScreenGap = BarPanel(level: .statusBar, ownSpaceOnly: true)
        // Start invisible, so a new panel can never flash up at full strength for
        // a frame before its opacity is set.
        fullScreenWing.alphaValue = 0
        fullScreenGap.alphaValue = 0
    }

    /// The window server says a hidden bar is about to slide down: look at a high
    /// rate for the next moment so the Left Wing appears with it, not after it.
    private var revealBoost: Timer?


    private func menuBarWillShow() {
        // Also sent constantly on desktops (app and tab switches): nothing to do there.
        guard autoHiding, !menuBarVisible else { return }
        if barEvents { return } // the bar's own show event follows within a few ms
        revealBoost?.invalidate()
        let until = Date().addingTimeInterval(0.4)
        revealBoost = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.autoHiding, !self.menuBarVisible, Date() < until else { return timer.invalidate() }
                self.checkReveal()
            }
        }
        checkReveal()
    }

    // MARK: Bar shown / hidden, from the window server

    /// The window server reports the bar's windows appearing and disappearing.
    private var barEvents = false
    /// A swipe between Spaces is under way (the bar appeared without the pointer
    /// at the top); scans taken now read positions mid-slide, so they wait.
    private var swipeUntil = Date.distantPast
    private var barCheck: Timer?
    private var swipeCheck: Timer?

    /// Which way the running bar check is looking: one burst of 20+ events
    /// (one per bar window) needs only one check.
    private var barCheckShowing: Bool?
    /// When macOS said the bar appeared, to log how far behind it the Left Wing is.
    private var barSignalAt: Date?

    /// The pointer is where a full-screen reveal starts (or near it).
    private var pointerNearTop: Bool {
        guard let screen = NSScreen.screens.first else { return true }
        return screen.frame.maxY - NSEvent.mouseLocation.y <= 60
    }

    private func barWindowShown() {
        guard !menuBarVisible else { return }
        let signalAt = Date()
        // The brief bar macOS draws on arriving in a full-screen app (see spaceDidChange).
        if autoHiding, Date().timeIntervalSince(lastSpaceChangeAt) < 0.4, !pointerNearTop { return }
        // Not a reveal by the pointer: a swipe between Spaces, or one that bounces
        // back at the end of the row. This Space's bar stays hidden all through it,
        // so the Left Wing does too (and scans wait: positions are mid-slide). A
        // bar shown some other way (the keyboard) is picked up by a look just after.
        if autoHiding, !pointerNearTop {
            swipeUntil = Date().addingTimeInterval(1.5)
            swipeCheck?.invalidate()
            swipeCheck = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            return
        }
        swipeUntil = .distantPast // a real reveal: nothing to wait for
        if barCheckShowing == true, barCheck?.isValid == true { return }
        barCheck?.invalidate()
        barCheckShowing = true
        barSignalAt = signalAt
        // The bar is drawn ~12 ms after this signal; show the Left Wing once it
        // is, so a window that isn't the bar can never bring it up.
        var tries = 0
        confirmBar()
        guard !menuBarVisible else { return }
        barCheck = Timer.scheduledTimer(withTimeInterval: 1.0 / 240, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                tries += 1
                guard let self, !self.menuBarVisible, tries <= 40 else { return timer.invalidate() }
                self.confirmBar()
            }
        }
    }

    private func barWindowHidden() {
        // One icon window going (an app quitting) doesn't mean the bar went:
        // look a few times over the next 100 ms.
        guard menuBarVisible else { return }
        if barCheckShowing == false, barCheck?.isValid == true { return }
        barCheck?.invalidate()
        barCheckShowing = false
        var tries = 0
        confirmBar()
        guard menuBarVisible else { return }
        barCheck = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                tries += 1
                guard let self, self.menuBarVisible, tries <= 6 else { return timer.invalidate() }
                self.confirmBar()
            }
        }
    }

    /// The menu bar is showing on this Space: in full screen, only once it's in
    /// its place (not sliding past with a desktop being swiped).
    private var barShowing: Bool {
        autoHiding ? MenuBarState.barInPlace() : MenuBarState.statusIconsDrawn()
    }

    private func confirmBar() {
        let drawn = barShowing
        // At the end of a swipe the native bar is gone at once (no slide): so is the Left Wing.
        if drawn != menuBarVisible { setMenuBarVisible(drawn, fade: Date() < swipeUntil || !autoHiding ? false : nil) }
    }

    private func keepPanelsOnActiveSpace() {
        guard notchShouldShow, menuBarVisible, MenuBarState.statusIconsDrawn() else { return }
        notchPanel.showOnActiveSpace()
    }

    /// `menus`: the front app changed, so read its menus' width even while the bar is hidden.
    private func tick(menus: Bool = false) {
        // The kind of Space changed before its notification arrived: handle the
        // change now, fully (it replaces this Space's Left Wing and settles the
        // bar), rather than switching mode with the old Space's bar state.
        let known = MenuBarState.spaceIsFullScreen()
        if let fullScreen = known,
           (fullScreen || UserDefaults.standard.bool(forKey: "_HIHideMenuBar")) != autoHiding,
           Date().timeIntervalSince(lastSpaceChangeAt) > 0.5 {
            return spaceDidChange(source: "Space type")
        }
        let maxX = MenuBarState.appMenusMaxX(reading: menus || !isBarAway)
        // A shown menu bar always has some icon drawn (the clock at least); none
        // drawn means it's hidden, whatever the front app says about full screen.
        // Just after arriving in full screen, the brief bar macOS draws then
        // doesn't count (only a pointer at the top reveals it).
        let arriving = autoHiding && Date().timeIntervalSince(lastSpaceChangeAt) < 0.4 && !pointerNearTop
        let drawn = !arriving && !(autoHiding && Date() < swipeUntil) && barShowing
        // Just after a Space change macOS still reports the old front app (full
        // screen or not), so trust what was decided at the change for a moment.
        // (Only needed when the window server can't say which kind of Space this is.)
        let settling = known == nil && Date().timeIntervalSince(lastSpaceChangeAt) < 0.6
        setAutoHiding(settling ? lastSpaceHidden
            : known.map { $0 || UserDefaults.standard.bool(forKey: "_HIHideMenuBar") } ?? (MenuBarState.isAutoHiding() || !drawn))
        if let anchor = sections.icon.button?.effectiveAppearance {
            for panel in [desktopWing, fullScreenWing, desktopGap, fullScreenGap] { panel.appearance = anchor }
            // Pictures carry the bar's look; when it flips light/dark, use (or take) the other set.
            let look = anchor.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
            if look != images.appearance {
                images.appearance = look
                rescan()
            }
        }
        if let maxX, maxX != appMenusMaxX {
            appMenusMaxX = maxX
            rebuild(fade: false)
        }
        if drawn != menuBarVisible { setMenuBarVisible(drawn) } else { applyVisibility() }
        keepPanelsOnActiveSpace()
    }

    /// `fade`: nil = fade in full screen (the bar slides), false = at once.
    private func setMenuBarVisible(_ visible: Bool, fade: Bool? = nil) {
        let appeared = visible && !menuBarVisible
        let changed = visible != menuBarVisible
        menuBarVisible = visible
        if appeared && autoHiding {
            pointerLeftAt = nil
            missedScan = false // there's one below, once the bar is in its place
        }
        // In full screen the Left Wing fades with the bar sliding in and out; on a
        // desktop it simply follows.
        applyVisibility(fade: fade ?? autoHiding)
        // Everything below waits until the Left Wing is on: it isn't needed for it.
        if autoHiding, changed, let screen = NSScreen.screens.first {
            let shownAt = Date()
            let pointer = "pointer \(Int(screen.frame.maxY - NSEvent.mouseLocation.y)) pt from top"
            if !visible {
                Diag.log("wing.log", "full screen: bar hidden (\(pointer))")
            } else if let barSignalAt {
                Diag.log("wing.log", "full screen: bar shown; Left Wing on \(Int(shownAt.timeIntervalSince(barSignalAt) * 1000)) ms after macOS's signal (\(pointer))")
            } else {
                // No signal: say which windows were taken for the bar.
                Diag.log("wing.log", "full screen: bar shown, found by the backup check (\(pointer); drawn: \(MenuBarState.drawnStatusWindows()))")
            }
        }
        barSignalAt = nil
        if appeared && autoHiding {
            _ = MenuBarState.appMenusMaxX()
            revealedHeight = MenuBarState.revealedHeight(minimum: sections.icon.button?.window?.frame.height ?? 38)
        }
        // Placements read while the bar was hidden say "not drawn" for every icon;
        // read them again once it has finished sliding in.
        if appeared && autoHiding {
            // Nothing scanned yet (Wingbar started in full screen): scan now.
            if hiddenItems.isEmpty { rescan() }
            rescan(after: .milliseconds(300))
        }
    }

    // MARK: Full screen / auto-hiding menu bar

    /// While the bar hides itself, watch the pointer; near the top, check quickly
    /// whether the bar slid down so the Left Wing can appear (and leave) with it.
    /// When the window server reports the bar, only while it's down: every pointer
    /// movement wakes Wingbar otherwise, all the time in a full-screen app.
    private func updateRevealWatch() {
        let isWanted = autoHiding && !paused && (menuBarVisible || !barEvents)
        if !autoHiding { stopRevealTimer() }
        guard isWanted != (topMonitor != nil) else { return }
        if let topMonitor { NSEvent.removeMonitor(topMonitor) }
        topMonitor = nil
        guard isWanted else { return }
        topMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMovedWhileHiding() }
        }
    }

    private func pointerMovedWhileHiding() {
        guard let screen = NSScreen.screens.first else { return }
        let fromTop = screen.frame.maxY - NSEvent.mouseLocation.y
        if !barEvents, (fromTop <= 60 || menuBarVisible), revealTimer == nil {
            revealTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkReveal() }
            }
        }
        guard menuBarVisible else { return }
        // macOS keeps the bar while the pointer lingers up to ~90 pt down (measured),
        // so only go early once it's clearly past that; otherwise follow the bar.
        if fromTop > max(revealedHeight + 4, 110) {
            // Leaving the slid-down area: the bar is about to slide away, so go with it
            // (unless a menu is open, which keeps the bar).
            if pointerLeftAt == nil, !isDraggingIcon, !MenuBarState.isMenuOpen() {
                pointerLeftAt = Date()
                applyVisibility(fade: true)
                // The bar may stay after all (a popover is open, a tall toolbar):
                // show the Left Wing again if it's still there a second later.
                Timer.scheduledTimer(withTimeInterval: 1.1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.autoHiding, let left = self.pointerLeftAt,
                              Date().timeIntervalSince(left) >= 1, self.barShowing else { return }
                        self.pointerLeftAt = nil
                        self.applyVisibility(fade: false)
                    }
                }
            }
        } else if pointerLeftAt != nil {
            // Came back before the bar went: show again.
            pointerLeftAt = nil
            applyVisibility(fade: true)
        }
    }

    private func checkReveal() {
        guard autoHiding, let screen = NSScreen.screens.first else {
            pointerLeftAt = nil
            return stopRevealTimer()
        }
        let drawn = barShowing
        if !drawn, pointerLeftAt != nil { pointerLeftAt = nil }
        if drawn != menuBarVisible { setMenuBarVisible(drawn) }
        // The pointer left but the bar stayed (a menu opened, or macOS kept it): show again.
        if drawn, let left = pointerLeftAt, Date().timeIntervalSince(left) > 1 {
            pointerLeftAt = nil
            applyVisibility(fade: true)
        }
        // Done once the bar is gone and the pointer has left the top.
        if !drawn && screen.frame.maxY - NSEvent.mouseLocation.y > 60 { stopRevealTimer() }
    }

    private func stopRevealTimer() {
        revealTimer?.invalidate()
        revealTimer = nil
    }

    private func rescan(after delay: Duration) {
        Task {
            try? await Task.sleep(for: delay)
            rescan()
        }
    }

    /// A scan has been taken with the bar showing (see `rescan`).
    private var scannedShownBar = false

    private func rescan() {
        // Started in a full-screen app: read the icons once anyway, by position, so
        // the first reveal has them. A proper scan follows when the bar shows.
        let early = autoHiding && !menuBarVisible && !scannedShownBar
        if early || isBarAway { missedScan = true }
        if isBarAway, !early { return }
        if Date() < swipeUntil { return rescan(after: .milliseconds(400)) }
        let own = sections.ownWindowIDs
        scanGeneration += 1
        let generation = scanGeneration
        Task {
            let result = await MenuBarScanner.scanInBackground(excluding: own, barHidden: early)
            // A newer scan already landed; this one is stale.
            guard generation > appliedGeneration else { return }
            // With the bar hidden, every icon reads as "not drawn"; keep the last
            // scan taken while it showed.
            let shown = barShowing
            if early ? shown : !shown { return }
            if shown { scannedShownBar = true }
            let firstScan = appliedGeneration == 0
            appliedGeneration = generation
            scan = result
            noteTitleChanges(result)
            let signature = result.items.map { "\($0.id)@\(Int($0.frame.minX))/\(Int($0.frame.width))/\($0.placement)" }.joined(separator: ",")
            if signature == lastScanSignature { quietScans += 1 } else {
                lastScanSignature = signature
                if quietScans >= 4 { quietScans = 0; restartScanTimer() } else { quietScans = 0 }
            }
            let prefs = self.prefs
            let candidates = result.items.filter { $0.placement != .visible && prefs.rule(for: $0.id) != .never }
            // One scan can be wrong (taken mid-slide, mid-Space-switch, or while
            // an icon's width changes), so the Left Wing only changes when two
            // scans ~0.35 s apart agree: new icons wait to be confirmed, and icons
            // that seem to have left stay until confirmed gone (or their app quit).
            let known = Set(hiddenItems.map(\.id)).union(unconfirmedHidden)
            let confirmed = candidates.filter { firstScan || known.contains($0.id) }
            let fresh = candidates.filter { !(firstScan || known.contains($0.id)) }
            let candidateIDs = Set(candidates.map(\.id))
            let leaving = hiddenItems.filter { item in
                !candidateIDs.contains(item.id) && !unconfirmedGone.contains(item.id)
                    && NSRunningApplication(processIdentifier: item.pid) != nil
                    && result.items.contains { $0.id == item.id } // still on the bar at all
            }
            // Keep the leaving ones for now, with their latest position.
            let kept = leaving.map { old in result.items.first { $0.id == old.id } ?? old }
            unconfirmedHidden = Set(fresh.map(\.id))
            unconfirmedGone = Set(leaving.map(\.id))
            hiddenItems = firstScan ? confirmed : Self.merged(confirmed, kept, previous: hiddenItems)
            if !fresh.isEmpty || !leaving.isEmpty { rescan(after: .milliseconds(350)) }
            WindowServerEvents.watchMenuBarWindows(result.barWindows)
            reconcileLayout(with: result)
            await images.refresh(hiddenItems + [slotItem].compactMap { $0 }.filter { gap in !hiddenItems.contains { $0.id == gap.id } }, prefs: prefs)
            rebuild()
            setUpNotchPanel()
        }
    }

    /// `confirmed` plus `kept`, in the previous order where they were already shown
    /// (so nothing swaps places on a single scan).
    private static func merged(_ confirmed: [MenuBarItem], _ kept: [MenuBarItem], previous: [MenuBarItem]) -> [MenuBarItem] {
        let all = confirmed + kept
        let previousIndex = Dictionary(previous.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        return all.enumerated().sorted { a, b in
            switch (previousIndex[a.element.id], previousIndex[b.element.id]) {
            case let (x?, y?): x < y
            default: a.offset < b.offset
            }
        }.map(\.element)
    }

    private func restartImageTimer() {
        imageTimer?.invalidate()
        imageTimer = nil
        // Only live pictures need a timer: everything (live mode) or the icons marked live.
        let interval = prefs.liveRefreshInterval
        // Without Screen Recording there are no new pictures to take.
        let anyLive = prefs.screenRecordingEnabled && (prefs.iconPictures == .live || prefs.iconPictures == .captureOnce && !prefs.liveItems.isEmpty)
        guard interval > 0, anyLive else { return }
        imageTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, (self.targets[ObjectIdentifier(self.wingPanel)] ?? 0) > 0 || self.overflowPanel.isVisible else { return }
                Task {
                    let resized = await self.images.refresh(self.hiddenItems + [self.slotItem].compactMap { $0 }.filter { gap in !self.hiddenItems.contains { $0.id == gap.id } }, prefs: self.prefs)
                    if resized { self.rebuild() } else { self.refreshImagesInPlace() }
                }
            }
        }
    }

    // MARK: - Entries

    private var scaleFactor: CGFloat { CGFloat(prefs.iconScale) }

    func displayImage(for item: MenuBarItem) -> NSImage? {
        if let image = images.image(for: item) { return image }
        // No capture (no Screen Recording, or a parked item without a window): app icon.
        // The same picture each time, so its button isn't drawn again for nothing.
        if prefs.fallbackIconStyle != .monochrome, let cached = colorIcons[item.pid] { return cached }
        guard let appIcon = NSRunningApplication(processIdentifier: item.pid)?.icon else { return nil }
        let side: CGFloat = prefs.fallbackIconStyle == .monochrome ? 16 : 17
        if prefs.fallbackIconStyle == .monochrome {
            // Building it walks every pixel; do that once per app.
            if let cached = monochromeIcons[item.pid] { return cached }
            if let mono = Self.monochrome(appIcon, side: side) {
                monochromeIcons[item.pid] = mono
                return mono
            }
        }
        let icon = appIcon.copy() as! NSImage
        icon.size = NSSize(width: side, height: side)
        colorIcons[item.pid] = icon
        return icon
    }

    /// The app icon as a template: brightness becomes opacity, so it takes the
    /// menu bar's text color like a native item instead of a colored tile.
    private static func monochrome(_ icon: NSImage, side: CGFloat) -> NSImage? {
        let px = Int(side * 2)
        guard let cg = icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: px, height: px))
        guard let data = ctx.data?.bindMemory(to: UInt8.self, capacity: px * px * 4) else { return nil }
        // Brightness becomes opacity. Most app icons are a light glyph on a darker
        // tile or the reverse, so try both polarities and keep the smaller shape
        // (the glyph), unless it's nearly empty; a solid tile reads as noise.
        let count = px * px
        var lum = [Double](repeating: 0, count: count), alpha = [Double](repeating: 0, count: count)
        for p in 0..<count {
            let a = Double(data[p * 4 + 3]) / 255
            alpha[p] = a
            guard a > 0 else { continue }
            lum[p] = (0.299 * Double(data[p * 4]) + 0.587 * Double(data[p * 4 + 1]) + 0.114 * Double(data[p * 4 + 2])) / (255 * a)
        }
        func coverage(_ invert: Bool) -> Double {
            var sum = 0.0
            for p in 0..<count { sum += max(0, min(1, ((invert ? 1 - lum[p] : lum[p]) - 0.25) / 0.6)) * alpha[p] }
            return sum / Double(count)
        }
        let plain = coverage(false), inverted = coverage(true)
        let invert = min(plain, inverted) < 0.04 ? inverted > plain : inverted < plain
        for p in 0..<count {
            let l = invert ? 1 - lum[p] : lum[p]
            data[p * 4] = 0; data[p * 4 + 1] = 0; data[p * 4 + 2] = 0
            data[p * 4 + 3] = UInt8(max(0, min(1, (l - 0.25) / 0.6)) * alpha[p] * 255)
        }
        guard let out = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: out, size: NSSize(width: side, height: side))
        image.isTemplate = true
        return image
    }

    private func groupImage(_ group: ItemGroup) -> NSImage? {
        let image = NSImage(systemSymbolName: group.symbol, accessibilityDescription: group.name)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        image?.isTemplate = true
        return image
    }

    /// Items (and groups standing in for their members) in display order.
    /// Hidden icons whose real slot is wholly right of the notch and on screen:
    /// they're drawn there (the gap filler), not in the Left Wing.
    /// The icon in the first slot right of the notch, drawn by Wingbar in place.
    /// macOS sometimes leaves that slot blank (the icon starts too close to the
    /// notch) and sometimes draws it, flipping as neighbours change width. The
    /// copy stays as long as the same icon holds the slot, whether or not macOS
    /// draws it too (same picture, same spot), so nothing flickers.
    private var gapItemID: String?

    private var inPlaceItems: [MenuBarItem] {
        guard let notch = scan.notch ?? MenuBarScanner.currentNotch(), let span = notch.notchSpan else { return [] }
        guard let slot = slotItem else { return [] }
        // Drawn over the real icon only with a true picture of it (then it's the
        // same image in the same spot); otherwise (no Screen Recording, no picture
        // yet) only when macOS leaves the slot blank, or it would show two icons.
        if images.image(for: slot) != nil { return [slot] }
        return Self.isUndrawn(slot) ? [slot] : []
    }

    /// The icon in the first slot right of the notch. It never goes into the
    /// Left Wing: deciding by whether macOS happens to draw it flipped it between
    /// the two (each flip rebuilt the whole Left Wing: a flicker).
    private var slotItem: MenuBarItem? {
        guard let notch = scan.notch ?? MenuBarScanner.currentNotch(), let span = notch.notchSpan else { return nil }
        return scan.items.filter { item in
            item.windowID != nil && item.placement != .parked && prefs.group(containing: item.id) == nil
                && prefs.rule(for: item.id) != .never
                && item.frame.minX >= span.upperBound - 2 && item.frame.minX <= span.upperBound + 32
                && item.frame.maxX <= notch.screenFrame.maxX
        }.min { $0.frame.minX < $1.frame.minX }
    }

    /// The bar is drawn but this icon's window isn't.
    private static func isUndrawn(_ item: MenuBarItem) -> Bool {
        guard let id = item.windowID else { return false }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let level = Int(CGWindowLevelForKey(.statusWindow)), own = getpid()
        var barDrawn = false
        for w in list where (w[kCGWindowLayer as String] as? Int) == level && (w[kCGWindowOwnerPID as String] as? Int32) != own
            && !MenuBarState.isTransitionCopy(w) {
            if (w[kCGWindowNumber as String] as? UInt32) == id { return false }
            if let b = w[kCGWindowBounds as String] as? [String: CGFloat], b["Y"] == 0 { barDrawn = true }
        }
        return barDrawn
    }

    private func entries() -> [WingEntry] {
        let inPlace = Set([slotItem?.id].compactMap { $0 })
        // Watched icons that just changed come first, whatever their rule.
        let now = Date()
        let popped = scan.items.filter { item in
            (popUntil[item.id].map { $0 > now } ?? false) && item.placement != .visible && !inPlace.contains(item.id)
        }
        let poppedIDs = Set(popped.map(\.id))
        var result = popped.map { item in
            WingEntry(kind: .item(item.id), width: (displayImage(for: item)?.size.width ?? 18) * scaleFactor)
        }
        let ordered = WingOrdering.sorted(hiddenItems.filter { !inPlace.contains($0.id) && !poppedIDs.contains($0.id) }, by: prefs)
        var placedGroups = Set<UUID>()
        for item in ordered {
            if let group = prefs.group(containing: item.id) {
                guard placedGroups.insert(group.id).inserted else { continue }
                let width = (groupImage(group)?.size.width ?? 18) * scaleFactor
                result.append(WingEntry(kind: .group(group.id.uuidString), width: width))
            } else {
                let width = (displayImage(for: item)?.size.width ?? 18) * scaleFactor
                result.append(WingEntry(kind: .item(item.id), width: width, overflowOnly: prefs.rule(for: item.id) == .overflowOnly))
            }
        }
        return result
    }

    private func item(_ id: String) -> MenuBarItem? {
        hiddenItems.first { $0.id == id }
            ?? (id == gapItemID || popUntil[id] != nil ? scan.items.first { $0.id == id } : nil)
    }

    // MARK: - Watching icons for changes

    /// When a watched icon last changed (it keeps a dot until clicked), and until
    /// when one that isn't normally in the Left Wing is shown there.
    private var changedAt: [String: Date] = [:]
    private var popUntil: [String: Date] = [:]
    /// Icons the Left Wing showed in its last layout.
    private var shownInWing = Set<String>()
    private var watchTimer: Timer?

    private func restartWatchTimer() {
        watchTimer?.invalidate()
        watchTimer = nil
        guard prefs.mayCapture, !prefs.watchedItems.isEmpty, !paused else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkWatched() }
        }
        watchTimer?.tolerance = 1
        checkWatched()
    }

    /// Picture changes (Screen Recording on): re-take watched icons' pictures.
    private func checkWatched() {
        guard !paused, prefs.mayCapture else { return }
        let targets = scan.items.filter { prefs.watchedItems.contains($0.id) && $0.windowID != nil }
        guard !targets.isEmpty else { return }
        Task { handleChanges(await images.recaptureForChanges(targets, prefs: prefs)) }
    }

    /// Text changes, free with every scan: the label macOS gives each icon
    /// (Earshot's count, a usage %, Wi-Fi bars). No Screen Recording needed.
    private var lastTitles: [String: String] = [:]

    private func noteTitleChanges(_ result: ScanResult) {
        var changed = Set<String>()
        for item in result.items where prefs.watchedItems.contains(item.id) {
            if let old = lastTitles[item.id], old != item.title { changed.insert(item.id) }
            lastTitles[item.id] = item.title
        }
        handleChanges(changed)
    }

    private func handleChanges(_ changed: Set<String>) {
        guard !changed.isEmpty else { return }
        do {
            let now = Date()
            for id in changed {
                changedAt[id] = now
                guard !shownInWing.contains(id) else { continue }
                popUntil[id] = now.addingTimeInterval(10)
                Timer.scheduledTimer(withTimeInterval: 10.1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let until = self.popUntil[id], until <= Date() else { return }
                        self.popUntil[id] = nil
                        self.rebuild()
                    }
                }
            }
            Diag.log("wing.log", "changed: " + changed.compactMap { id in scan.items.first { $0.id == id }?.displayName }.joined(separator: ", "))
            rebuild()
        }
    }

    private func members(of groupID: String) -> [MenuBarItem] {
        guard let group = prefs.groups.first(where: { $0.id.uuidString == groupID }) else { return [] }
        return group.itemIDs.compactMap(item)
    }

    /// Overflow entries with groups expanded into their members.
    private func flattened(_ kinds: [WingEntry.Kind]) -> [MenuBarItem] {
        kinds.flatMap { kind -> [MenuBarItem] in
            switch kind {
            case let .item(id): item(id).map { [$0] } ?? []
            case let .group(id): members(of: id)
            }
        }
    }

    // MARK: - Left Wing

    /// Lays out the icons and puts them in both Left Wings (and both gap fillers),
    /// then applies visibility. Building never depends on whether the bar is
    /// showing, so the views are always ready before they're needed.
    private func rebuild(fade: Bool = false) {
        // Mid ⌘-drag: leave the Left Wing's icons (and the one being dragged) as
        // they are; just make sure the right panels show.
        guard !isDraggingIcon else { return applyVisibility(fade: fade) }
        let entries = entries()
        guard let notch = scan.notch ?? MenuBarScanner.currentNotch(),
              NSScreen.screens.contains(where: { $0.frame == notch.screenFrame }),
              let bar = sections.icon.button?.window?.frame,
              prefs.leftWingEnabled, let menusMaxX = appMenusMaxX else {
            wingReady = false
            gapReady = false
            overflowKinds = entries.map(\.kind)
            let why = !prefs.leftWingEnabled ? "turned off" : appMenusMaxX == nil ? "can't read the front app's menus" : "no notched screen"
            logWing("hidden (\(why)); \(describe(entries.map(\.kind)))")
            return applyVisibility(fade: fade)
        }
        let spacing = CGFloat(prefs.spacing)
        let region = WingLayout.region(notch: notch, appMenusMaxX: menusMaxX, gapAfterMenus: CGFloat(prefs.gapAfterMenus))
        let layout = WingLayout.layout(entries: entries, region: region, spacing: spacing,
                                       overflowButtonWidth: 18 * scaleFactor, alignment: prefs.alignment)
        overflowKinds = layout.overflow
        let shownKinds = layout.slots.compactMap { slot -> WingEntry.Kind? in
            if case let .entry(kind) = slot.kind { return kind } else { return nil }
        }
        logWing("menus end \(Int(menusMaxX)), room \(region.map { "\(Int($0.lowerBound))–\(Int($0.upperBound))" } ?? "none"); "
            + "shown: \(describe(shownKinds)); overflow: \(describe(layout.overflow)); "
            + "left out: \(describeLeftOut())")
        buildGap(bar: bar)
        guard let first = layout.slots.first, let last = layout.slots.last else {
            wingReady = false
            return applyVisibility(fade: fade)
        }
        // Panel spans the slots plus half the spacing on each side, at the menu bar's height.
        let pad = max(spacing / 2, 4)
        let minX = first.x - pad, maxX = last.x + last.width + pad
        let frame = NSRect(x: minX, y: bar.minY, width: maxX - minX, height: bar.height)
        wingFrame = frame
        // Rebuilding the views costs a redraw; skip it when nothing changed.
        shownInWing = Set(shownKinds.flatMap { kind -> [String] in
            switch kind {
            case let .item(id): [id]
            case let .group(id): members(of: id).map(\.id)
            }
        })
        let dots = shownInWing.filter(showsDot).sorted().joined(separator: ",")
        let signature = "\(frame)|\(prefs.background)|\(scaleFactor)|dots:\(dots)|" + layout.slots.map { slot in
            switch slot.kind {
            case .overflow: "‹\(slot.x)"
            case let .entry(.item(id)): "\(id)@\(slot.x)/\(slot.width)"
            case let .entry(.group(id)): "g\(id)@\(slot.x)"
            }
        }.joined(separator: ",")
        for panel in [desktopWing, fullScreenWing] {
            let key = ObjectIdentifier(panel)
            if signatures[key] == signature, panel.contentView != nil { continue }
            signatures[key] = signature
            panel.contentView = makeWingContent(layout: layout, frame: frame, pad: pad)
            panel.appearance = sections.icon.button?.effectiveAppearance
            panel.setFrame(frame, display: true)
        }
        refreshImagesInPlace()
        wingReady = true
        applyVisibility(fade: fade)
    }

    private func makeWingContent(layout: WingLayoutResult, frame: NSRect, pad: CGFloat) -> NSView {
        let minX = frame.minX + pad
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        if prefs.background == .pill {
            content.wantsLayer = true
            content.layer?.cornerRadius = min(frame.height - 10, 24) / 2
            content.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
        for slot in layout.slots {
            let button = WingButton(frame: NSRect(x: slot.x - minX, y: 0, width: slot.width + pad * 2, height: frame.height))
            button.scale = scaleFactor
            button.highlightInset = max(pad - 5, 0)
            switch slot.kind {
            case .overflow:
                let image = NSImage(systemSymbolName: "chevron.compact.left", accessibilityDescription: "More icons")?
                    .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
                image?.isTemplate = true
                button.image = image
                button.toolTip = "\(flattened(overflowKinds).count) more"
                button.onClick = { [weak self] b in self?.toggleOverflow(.button(self?.screenRect(of: b) ?? .zero)); b.isHighlighted = false }
            case let .entry(.item(id)):
                guard let item = item(id) else { continue }
                button.image = displayImage(for: item)
                button.toolTip = item.displayName
                button.identifier = NSUserInterfaceItemIdentifier(id)
                button.showsDot = showsDot(id)
                // Look the item up when clicked: these views can outlive the scan they came from.
                button.onClick = { [weak self] b in
                    guard let self, let current = self.item(id) else { return }
                    self.activate(current, from: b)
                }
                button.onRightClick = { [weak self] b, event in
                    guard let self, let current = self.item(id) else { return }
                    self.secondaryClick(current, event: event, in: b)
                }
                button.onCommandDrop = { [weak self] _, point in self?.commandDropped(id, at: point) }
                button.onDragStateChange = { [weak self] dragging in self?.isDraggingIcon = dragging }
            case let .entry(.group(id)):
                guard let group = prefs.groups.first(where: { $0.id.uuidString == id }) else { continue }
                button.image = groupImage(group)
                button.toolTip = "\(group.name) (\(members(of: id).count))"
                button.onClick = { [weak self] b in
                    self?.toggleOverflow(.group(group.id, self?.screenRect(of: b) ?? .zero))
                    b.isHighlighted = false
                }
            }
            content.addSubview(button)
        }
        if prefs.background == .separator {
            let line = NSBox(frame: NSRect(x: 0, y: (frame.height - 16) / 2, width: 1, height: 16))
            line.boxType = .separator
            content.addSubview(line)
        }
        return content
    }

    private func showsDot(_ id: String) -> Bool {
        prefs.changeDot && prefs.watchedItems.contains(id) && changedAt[id] != nil
    }

    /// Opacity the Left Wing should have while shown ("on hover" mode fades it out
    /// when the pointer is away from the bar).
    private var wingAlpha: CGFloat {
        prefs.visibility == .onHover && !pointerOnBar ? 0 : 1
    }

    // MARK: - Gap filler (right of the notch)

    private func makeButton(for item: MenuBarItem, frame: NSRect) -> WingButton {
        let id = item.id
        let button = WingButton(frame: frame)
        button.scale = scaleFactor
        button.image = displayImage(for: item)
        button.toolTip = item.displayName
        button.identifier = NSUserInterfaceItemIdentifier(id)
        button.onClick = { [weak self] b in
            guard let self, let current = self.item(id) else { return }
            self.activate(current, from: b)
        }
        button.onRightClick = { [weak self] b, event in
            guard let self, let current = self.item(id) else { return }
            self.secondaryClick(current, event: event, in: b)
        }
        button.onCommandDrop = { [weak self] _, point in self?.commandDropped(id, at: point) }
        button.onDragStateChange = { [weak self] dragging in self?.isDraggingIcon = dragging }
        return button
    }

    /// Puts the icon macOS leaves undrawn right of the notch into both gap fillers.
    private func buildGap(bar: NSRect) {
        let items = inPlaceItems
        gapItemID = items.first?.id
        guard let first = items.first, let last = items.last else {
            gapReady = false
            return
        }
        let frame = NSRect(x: first.frame.minX, y: bar.minY, width: last.frame.maxX - first.frame.minX, height: bar.height)
        let signature = "\(frame)|\(scaleFactor)|" + items.map { "\($0.id)@\($0.frame.minX)/\($0.frame.width)" }.joined(separator: ",")
        for panel in [desktopGap, fullScreenGap] {
            let key = ObjectIdentifier(panel)
            if signatures[key] == signature, panel.contentView != nil { continue }
            signatures[key] = signature
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            for item in items {
                content.addSubview(makeButton(for: item, frame: NSRect(x: item.frame.minX - frame.minX, y: 0,
                                                                       width: item.frame.width, height: frame.height)))
            }
            panel.contentView = content
            panel.appearance = sections.icon.button?.effectiveAppearance
            panel.setFrame(frame, display: true) // moves with the icon at once
        }
        gapReady = true
    }

    /// One wing.log line per change in what the Left Wing shows, and why.
    private func logWing(_ line: String) {
        guard line != lastWingLog else { return }
        lastWingLog = line
        Diag.log("wing.log", line)
    }

    private func describe(_ kinds: [WingEntry.Kind]) -> String {
        let names = flattened(kinds).map { item in
            let picture = images.image(for: item) != nil ? "" : " [no picture]"
            return "\(item.displayName) (\(item.placement.rawValue))\(picture)"
        }
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }

    /// Hidden icons that aren't in the Left Wing at all, and why.
    private func describeLeftOut() -> String {
        let ruledOut = scan.items.filter { $0.placement != .visible && prefs.rule(for: $0.id) == .never }
        return ruledOut.isEmpty ? "none" : ruledOut.map { "\($0.displayName) (Don't show)" }.joined(separator: ", ")
    }

    private func refreshImagesInPlace() {
        let buttons = [desktopWing, fullScreenWing, desktopGap, fullScreenGap].flatMap { $0.contentView?.subviews ?? [] }
        for case let button as WingButton in buttons {
            guard let id = button.identifier?.rawValue, let item = item(id) else { continue }
            button.image = displayImage(for: item)
        }
    }

    private func screenRect(of view: NSView) -> NSRect {
        guard let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    // MARK: - Notch hover

    private func setUpNotchPanel() {
        guard prefs.notchHoverEnabled, !prefs.screenshotShelf, let notch = MenuBarScanner.currentNotch(), let span = notch.notchSpan,
              let bar = sections.icon.button?.window?.frame else {
            notchPanel.orderOut(nil)
            notchShouldShow = false
            return
        }
        let frame = NSRect(x: span.lowerBound, y: bar.minY, width: span.upperBound - span.lowerBound, height: bar.height)
        if notchPanel.frame != frame || notchPanel.contentView == nil {
            let view = HoverView(frame: NSRect(origin: .zero, size: frame.size))
            view.onEnter = { [weak self] in self?.notchHover(true) }
            view.onExit = { [weak self] in self?.notchHover(false) }
            view.onClick = { [weak self] in self?.toggleOverflow(.notch) }
            notchPanel.contentView = view
            notchPanel.setFrame(frame, display: false)
        }
        notchShouldShow = true
        notchPanel.showOnActiveSpace()
    }

    private func notchHover(_ inside: Bool) {
        pointerInNotch = inside
        hoverTask?.cancel()
        if inside {
            let delay = prefs.notchHoverDelay
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.pointerInNotch else { return }
                self.showOverflow(.notch)
            }
        } else {
            scheduleHoverClose()
        }
    }

    private func scheduleHoverClose() {
        guard overflowAnchor == .notch else { return }
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self, !self.pointerInNotch, !self.pointerInOverflow else { return }
            self.closeOverflow()
        }
    }

    // MARK: - Overflow

    private func toggleOverflow(_ anchor: OverflowAnchor) {
        if overflowPanel.isVisible, overflowAnchor == anchor { closeOverflow() } else { showOverflow(anchor) }
    }

    private func showOverflow(_ anchor: OverflowAnchor) {
        let items: [MenuBarItem]
        switch anchor {
        case .notch: items = flattened(entries().map(\.kind))
        case .button: items = flattened(overflowKinds)
        case let .group(id, _): items = members(of: id.uuidString)
        }
        guard !items.isEmpty, let notch = MenuBarScanner.currentNotch(),
              let screen = NSScreen.screens.first(where: { $0.frame == notch.screenFrame }) ?? NSScreen.main,
              let bar = sections.icon.button?.window?.frame else { return }

        let content: NSView
        let size: NSSize
        switch prefs.overflowStyle {
        case .bar:
            let spacing: CGFloat = 6, height: CGFloat = 34
            let widths = items.map { (displayImage(for: $0)?.size.width ?? 18) * scaleFactor + spacing * 2 }
            size = NSSize(width: widths.reduce(0, +) + 12, height: height + 8)
            content = NSView(frame: NSRect(origin: .zero, size: size))
            var x: CGFloat = 6
            for (item, width) in zip(items, widths) {
                let button = WingButton(frame: NSRect(x: x, y: 4, width: width, height: height))
                button.image = displayImage(for: item)
                button.scale = scaleFactor
                button.highlightInset = 1
                button.toolTip = item.displayName
                button.onClick = { [weak self] b in self?.activate(item, from: b) }
                button.onRightClick = { [weak self] b, event in self?.showContextMenu(for: item, event: event, in: b) }
                content.addSubview(button)
                x += width
            }
        case .list:
            let rowHeight: CGFloat = 26
            let width = min(max(items.map { WingRow.width(for: $0.displayName) }.max() ?? 180, 180), 340)
            size = NSSize(width: width, height: CGFloat(items.count) * rowHeight + 10)
            content = FlippedView(frame: NSRect(origin: .zero, size: size))
            for (i, item) in items.enumerated() {
                let row = WingRow(icon: displayImage(for: item), title: item.displayName)
                row.frame = NSRect(x: 0, y: 5 + CGFloat(i) * rowHeight, width: width, height: rowHeight)
                row.onClick = { [weak self] r in self?.activate(item, from: r) }
                row.onRightClick = { [weak self] r, event in self?.showContextMenu(for: item, event: event, in: r) }
                content.addSubview(row)
            }
        }

        let hover = HoverView(frame: NSRect(origin: .zero, size: size))
        hover.onEnter = { [weak self] in self?.pointerInOverflow = true }
        hover.onExit = { [weak self] in
            self?.pointerInOverflow = false
            self?.scheduleHoverClose()
        }
        let glass = GlassBackground.make(cornerRadius: 12, content: content)
        glass.frame = hover.bounds
        glass.autoresizingMask = [.width, .height]
        hover.addSubview(glass)

        let anchorRect: NSRect
        switch anchor {
        case .notch:
            let span = notch.notchSpan ?? (notch.screenFrame.midX...notch.screenFrame.midX)
            anchorRect = NSRect(x: span.lowerBound, y: bar.minY, width: span.upperBound - span.lowerBound, height: bar.height)
        case let .button(rect), let .group(_, rect):
            anchorRect = rect
        }
        var origin = NSPoint(x: anchorRect.midX - size.width / 2, y: bar.minY - size.height - 4)
        origin.x = min(max(origin.x, screen.frame.minX + 6), screen.frame.maxX - size.width - 6)

        overflowPanel.contentView = hover
        overflowPanel.hasShadow = true
        overflowPanel.appearance = nil
        overflowPanel.setFrame(NSRect(origin: origin, size: size), display: true)
        overflowPanel.showOnActiveSpace()
        overflowAnchor = anchor
        installClickMonitor()
    }

    private func closeOverflow() {
        overflowPanel.orderOut(nil)
        overflowAnchor = nil
        pointerInOverflow = false
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    /// Clicking anywhere else closes the overflow, like a menu.
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeOverflow() }
        }
    }

    // MARK: - Opening items

    /// Opens the app's real menu or panel, as a click on its real icon would, so
    /// every row, icon and control is there. Menus open at the real icon (by the
    /// notch); panels and popovers are moved under the Left Wing icon.
    private func activate(_ item: MenuBarItem, from view: NSView) {
        defer { (view as? WingButton)?.isHighlighted = false }
        if changedAt.removeValue(forKey: item.id) != nil {
            (view as? WingButton)?.showsDot = false
            Task { rebuild() }
        }
        guard let element = scan.element(for: item) else { return }
        // Clicking the icon again closes what it opened, like the real icon. The
        // click itself (outside the app) usually closes a menu or popover a moment
        // before it reaches us, so "just closed" counts as open too.
        if let popup = openPopup, popup.itemID == item.id, Date().timeIntervalSince(popup.lastSeen) < 0.4 {
            closePopup(popup)
            return
        }
        let anchor = screenRect(of: view)
        closeOverflow()
        guard !prefs.needsDirectClick.contains(item.id) else { return openFallback(item, element: element, from: view, anchor: anchor) }
        // A parked icon (macOS moved it off the bar) opens its real menu at the
        // screen's edge, and menus can't be moved: show a copy under the icon.
        if item.placement == .parked, view.window != nil, let menu = MenuMirror.menu(for: element) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 2 : -2), in: view)
            return
        }
        let before = Self.windowIDs(of: item.pid)
        // Pressing a status item that opens a menu doesn't return until the menu
        // closes, so press off the main thread.
        let target = UncheckedSendable(element)
        Thread.detachNewThread { _ = MenuBarScanner.pressOffMain(target.value) }
        Task {
            if await PopupPlacer.placeNewWindow(of: item.pid, baseline: before, under: anchor) {
                watchPopup(of: item, windows: Self.windowIDs(of: item.pid).subtracting(before))
            } else {
                // The app ignored the press: remember, and try another way.
                store.prefs.needsDirectClick.insert(item.id)
                openFallback(item, element: element, from: view, anchor: anchor)
            }
        }
    }

    /// What a Left Wing icon opened (its app's menu or panel), while it's open.
    private var openPopup: (itemID: String, pid: pid_t, windows: Set<Int>, lastSeen: Date)?
    private var popupTimer: Timer?

    private func watchPopup(of item: MenuBarItem, windows: Set<Int>) {
        guard !windows.isEmpty else { return }
        openPopup = (item.id, item.pid, windows, Date())
        popupTimer?.invalidate()
        popupTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let popup = self.openPopup else { return timer.invalidate() }
                if !Self.windowIDs(of: popup.pid).isDisjoint(with: popup.windows) {
                    self.openPopup?.lastSeen = Date()
                } else if Date().timeIntervalSince(popup.lastSeen) > 0.5 {
                    self.openPopup = nil
                    timer.invalidate()
                }
            }
        }
    }

    /// Closes a popup that's still open (panels that don't close on outside
    /// clicks): Escape to its app.
    private func closePopup(_ popup: (itemID: String, pid: pid_t, windows: Set<Int>, lastSeen: Date)) {
        openPopup = nil
        popupTimer?.invalidate()
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Self.windowIDs(of: popup.pid).isDisjoint(with: popup.windows) else { return }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down) // Escape
                event?.postToPid(popup.pid)
            }
        }
    }

    /// For apps that ignore a press: a copy of their menu under the icon if they
    /// have one, else show the real icon and click it.
    private func openFallback(_ item: MenuBarItem, element: AXUIElement, from view: NSView, anchor: NSRect) {
        if view.window != nil, let menu = MenuMirror.menu(for: element) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 2 : -2), in: view)
            return
        }
        reveal(item, under: anchor)
    }

    /// Right-click / two-finger tap: what the real icon does (its menu, or the
    /// app's own right-click menu, e.g. Quit). ⌥ + right-click shows Wingbar's options.
    private func secondaryClick(_ item: MenuBarItem, event: NSEvent, in view: NSView) {
        if event.modifierFlags.contains(.option) { return showContextMenu(for: item, event: event, in: view) }
        if let element = scan.element(for: item), MenuMirror.hasMenu(element), !prefs.needsDirectClick.contains(item.id) {
            return activate(item, from: view)
        }
        guard let window = item.windowID, !autoHiding || menuBarVisible else { return showContextMenu(for: item, event: event, in: view) }
        closeOverflow()
        Task {
            if await !mover.rightClick(window: window, pid: item.pid) {
                // The app's own right-click menu can't be reached from here.
                showContextMenu(for: item, event: event, in: view, appFirst: true)
            }
        }
    }

    private func hintName(_ item: MenuBarItem) -> String {
        item.bundleID?.hasPrefix("com.apple.") == true ? item.displayName : item.appName
    }

    private var hintAnchorY: CGFloat {
        (NSScreen.screens.first?.frame.maxY ?? 0) - (sections.icon.button?.window?.frame.height ?? 38)
    }

    /// For icons that ignore remote clicks: ⌘-drag the real icon into view
    /// (just right of Wingbar's line), click it, wait for its menu or popover to
    /// close, then move it back where it was.
    private func reveal(_ item: MenuBarItem, under anchor: NSRect? = nil) {
        guard !isRevealing else { return }
        guard prefs.moveToOpen, item.windowID != nil, item.pid != 0, !prefs.unmovable.contains(item.id) else { return showStuckHint(item) }
        isRevealing = true
        Task {
            defer {
                isRevealing = false
                rescan()
            }
            let own = sections.ownWindowIDs
            let fresh = await MenuBarScanner.scanInBackground(excluding: own)
            guard let current = fresh.items.first(where: { $0.id == item.id }), let window = current.windowID,
                  let dividerFrame = sections.hiddenDivider.button?.window?.frame,
                  let divider = MoveEngine.windowID(matching: dividerFrame) else { return showStuckHint(item) }

            // Neighbours on the bar, to put it back exactly where it was.
            let onBar = fresh.items.filter { $0.windowID != nil && $0.placement != .parked }.sorted { $0.frame.minX < $1.frame.minX }
            let index = onBar.firstIndex { $0.id == item.id }
            let left = index.flatMap { $0 > 0 ? onBar[$0 - 1].windowID : nil }
            let right = index.flatMap { $0 + 1 < onBar.count ? onBar[$0 + 1].windowID : nil }

            do {
                do {
                    try await mover.move(window: window, pid: current.pid, to: .rightOf(divider))
                } catch MoveEngine.Failure.ignored {
                    store.prefs.unmovable.insert(item.id)
                    return showStuckHint(item)
                }
                let baseline = MoveEngine.windowIDs(of: current.pid)
                let opened = try await mover.click(window: window, pid: current.pid)
                if opened, let anchor {
                    await PopupPlacer.placeNewWindow(of: current.pid, baseline: baseline, under: anchor, timeout: .milliseconds(300))
                }
                if !opened, let frame = MoveEngine.bounds(of: window), let screen = NSScreen.screens.first {
                    hint.show("Wingbar moved \(hintName(item)) here. Click it; it goes back when you're done.",
                              below: NSPoint(x: frame.midX, y: hintAnchorY), on: screen)
                }
                await waitForMenuToClose(pid: current.pid, baseline: baseline, alreadyOpen: opened)
                try await putBack(window: window, pid: current.pid, left: left, right: right)
            } catch {
                showStuckHint(item)
            }
        }
    }

    /// Waits for the app's menu/popover to open (if it hasn't) and close again.
    private func waitForMenuToClose(pid: pid_t, baseline: Set<Int>, alreadyOpen: Bool) async {
        var sawOpen = alreadyOpen
        let deadline = Date().addingTimeInterval(alreadyOpen ? 120 : 20)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(300))
            let isOpen = !MoveEngine.windowIDs(of: pid).subtracting(baseline).isEmpty
            if isOpen, !sawOpen { sawOpen = true }
            if sawOpen, !isOpen { break }
        }
        // Let the closing animation finish before the icon moves.
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Puts the icon back out of view. Drops only work at visible points next to
    /// drawn icons, so, in order:
    /// 1. left of its original right neighbour, if that edge is visible (exact slot);
    /// 2. left of the leftmost icon right of the notch, then the next one, checking
    ///    each time that the icon really ended up hidden (the first slot under the notch);
    /// 3. left of Wingbar's line, with the hidden section open.
    private func putBack(window: CGWindowID, pid: pid_t, left: CGWindowID?, right: CGWindowID?) async throws {
        guard let notch = MenuBarScanner.currentNotch() else { return }
        func visibleEdge(_ id: CGWindowID) -> Bool {
            guard let frame = MoveEngine.bounds(of: id), let screen = NSScreen.screens.first else { return false }
            return frame.minX > screen.frame.minX && frame.minX < screen.frame.maxX && !notch.isUnderNotch(frame)
        }
        func isHidden() -> Bool {
            guard let frame = MoveEngine.bounds(of: window) else { return true }
            return notch.isUnderNotch(frame) || !MoveEngine.isOnScreen(window)
        }

        let wasCollapsed = !sections.state.showsHidden
        if wasCollapsed {
            sections.toggle(includingAlwaysHidden: false)
            try? await Task.sleep(for: .milliseconds(400))
        }
        defer { if wasCollapsed { sections.collapse() } }

        if let right, right != window, visibleEdge(right) {
            try? await mover.move(window: window, pid: pid, to: .leftOf(right))
            if isHidden() { return }
        }
        guard let dividerFrame = sections.hiddenDivider.button?.window?.frame else { return }
        let fresh = await MenuBarScanner.scanInBackground(excluding: sections.ownWindowIDs)
        let candidates = fresh.items
            .filter { $0.windowID != nil && $0.windowID != window && $0.pid != getpid() }
            .filter { $0.frame.minX >= (notch.notchSpan?.upperBound ?? 0) && $0.frame.maxX <= dividerFrame.minX + 1 }
            .sorted { $0.frame.minX < $1.frame.minX }
        for candidate in candidates.prefix(3) {
            guard let id = candidate.windowID else { continue }
            try? await mover.move(window: window, pid: pid, to: .leftOf(id))
            if isHidden() { return }
        }
        guard let divider = MoveEngine.windowID(matching: dividerFrame) else { return }
        try await mover.move(window: window, pid: pid, to: .leftOf(divider))
    }

    /// Last resort: say why the icon can't be opened from Wingbar.
    private func showStuckHint(_ item: MenuBarItem) {
        guard let screen = NSScreen.screens.first, let span = MenuBarScanner.currentNotch()?.notchSpan else { return }
        let message = item.windowID == nil
            ? "macOS has no room for \(hintName(item)) at all, and it only opens from its own icon. Quit or hide a few menu bar apps to make space."
            : prefs.unmovable.contains(item.id)
            ? "\(hintName(item)) only opens from its own icon and ignores moves from other apps. In Arrange, move it into the menu bar list, or ⌘-drag it there yourself."
            : "Couldn't move \(hintName(item)) into view right now. Try again in a moment."
        hint.show(message, below: NSPoint(x: (span.lowerBound + span.upperBound) / 2, y: hintAnchorY), on: screen)
    }

    private static func windowIDs(of pid: Int32) -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.compactMap { $0[kCGWindowNumber as String] as? Int })
    }

    // MARK: - Context menu

    /// `appFirst`: the app's own right-click menu couldn't be reached (its icon is
    /// under the notch and it ignores synthetic clicks), so lead with what that
    /// menu is for (Open, Quit) and tuck Wingbar's options into a submenu.
    private func showContextMenu(for item: MenuBarItem, event: NSEvent, in view: NSView, appFirst: Bool = false) {
        let outer = NSMenu()
        outer.addItem(NSMenuItem.sectionHeader(title: item.displayName))
        outer.addItem(ClosureMenuItem("Open") { [weak self] in self?.activate(item, from: view) })
        let menu: NSMenu
        if appFirst {
            if let app = NSRunningApplication(processIdentifier: item.pid), app.processIdentifier != getpid() {
                outer.addItem(ClosureMenuItem("Quit \(app.localizedName ?? item.appName)") { app.terminate() })
            }
            outer.addItem(.separator())
            menu = NSMenu()
            let wingbar = NSMenuItem(title: "Wingbar", action: nil, keyEquivalent: "")
            wingbar.submenu = menu
            outer.addItem(wingbar)
        } else {
            outer.addItem(.separator())
            menu = outer
        }

        let rule = prefs.rule(for: item.id)
        for option in ItemRule.allCases {
            let entry = ClosureMenuItem(option == .automatic ? "Show in Left Wing" : option == .overflowOnly ? "Show Only in Overflow" : "Don't Show in Wingbar") { [weak self] in
                self?.store.setRule(option, for: item.id)
                self?.rescan()
            }
            entry.state = rule == option ? .on : .off
            menu.addItem(entry)
        }
        menu.addItem(.separator())

        let groupMenu = NSMenu()
        let current = prefs.group(containing: item.id)
        for group in prefs.groups {
            let entry = ClosureMenuItem(group.name) { [weak self] in self?.store.setGroup(group.id, for: item.id) }
            entry.state = current?.id == group.id ? .on : .off
            groupMenu.addItem(entry)
        }
        if !prefs.groups.isEmpty { groupMenu.addItem(.separator()) }
        groupMenu.addItem(ClosureMenuItem("New Group…") { [weak self] in self?.promptNewGroup(with: item) })
        if current != nil {
            groupMenu.addItem(ClosureMenuItem("Remove from Group") { [weak self] in self?.store.setGroup(nil, for: item.id) })
        }
        let groupItem = NSMenuItem(title: "Group", action: nil, keyEquivalent: "")
        groupItem.submenu = groupMenu
        menu.addItem(groupItem)

        if prefs.mayCapture, prefs.iconPictures == .captureOnce, item.windowID != nil {
            let live = ClosureMenuItem("Keep Picture Live") { [weak self] in
                guard let self else { return }
                if self.store.prefs.liveItems.contains(item.id) { self.store.prefs.liveItems.remove(item.id) } else { self.store.prefs.liveItems.insert(item.id) }
            }
            live.state = prefs.liveItems.contains(item.id) ? .on : .off
            live.toolTip = "Keep updating this icon's picture (for clocks, graphs and percentages)."
            menu.addItem(live)
        }
        do {
            let watch = ClosureMenuItem("Show When It Changes") { [weak self] in
                guard let self else { return }
                if self.store.prefs.watchedItems.contains(item.id) { self.store.prefs.watchedItems.remove(item.id) } else { self.store.prefs.watchedItems.insert(item.id) }
            }
            watch.state = prefs.watchedItems.contains(item.id) ? .on : .off
            watch.toolTip = "Watch this icon; when it changes it gets a dot, and if it isn't in the Left Wing it shows there for a few seconds."
            menu.addItem(watch)
        }
        if prefs.needsDirectClick.contains(item.id) {
            menu.addItem(ClosureMenuItem("Try Opening from Wingbar Again") { [weak self] in
                self?.store.prefs.needsDirectClick.remove(item.id)
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Wingbar Settings…") { [weak self] in self?.openSettings?() })
        // popUp works from a non-activating panel in a background app; popUpContextMenu doesn't.
        outer.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 2 : -2), in: view)
    }

    private func promptNewGroup(with item: MenuBarItem) {
        let alert = NSAlert()
        alert.messageText = "New Group"
        alert.informativeText = "Grouped icons share one spot in the Left Wing and open together."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Name, e.g. Network"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        store.addGroup(named: name.isEmpty ? "Group" : name, with: item.id)
    }

    /// Re-captures every hidden icon's picture once ("Refresh Icon Pictures").
    func refreshPictures() {
        Task {
            await images.refresh(hiddenItems, prefs: prefs, force: true)
            rebuild()
        }
    }

    func clearPictures() {
        images.clearDisk()
        rebuild()
    }

    /// Opens the overflow with every hidden icon (menu command, hotkey).
    func showAllHidden() {
        showOverflow(.notch)
    }
}

/// NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
