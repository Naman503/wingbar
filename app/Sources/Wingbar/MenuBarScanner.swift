import AppKit
import ApplicationServices
import WingbarCore

/// A snapshot of every status item, with the accessibility elements needed to press them.
struct ScanResult {
    var items: [MenuBarItem] = []
    /// Indexed by `MenuBarItem.extraIndex`.
    var elements: [AXUIElement] = []
    var notch: NotchGeometry?
    /// The menu bar's own windows, to be told when they show and hide.
    var barWindows: [UInt32] = []

    func element(for item: MenuBarItem) -> AXUIElement? {
        item.extraIndex.flatMap { elements.indices.contains($0) ? elements[$0] : nil }
    }
}

/// Finds status items the way the Phase 0 spike proved works on macOS 26:
/// the window list gives frames and on-screen state (no permission needed),
/// and each app's accessibility "extras menu bar" says who owns them.
enum MenuBarScanner {
    /// The built-in display's notch, or the main display's geometry when there is none.
    static func currentNotch() -> NotchGeometry? {
        let screen = NSScreen.screens.first { $0.auxiliaryTopLeftArea != nil } ?? NSScreen.screens.first
        guard let screen else { return nil }
        return NotchGeometry(screenFrame: screen.frame, leftArea: screen.auxiliaryTopLeftArea, rightArea: screen.auxiliaryTopRightArea)
    }

    /// - Parameters:
    ///   - ownWindows: window IDs of Wingbar's own status items.
    ///   - notch: read on the main thread (NSScreen isn't safe elsewhere).
    static func scan(excluding ownWindows: Set<UInt32>, notch: NotchGeometry?, barHidden: Bool = false) -> ScanResult {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = statusWindows(in: list).filter { !ownWindows.contains($0.windowID) }
        noteIcons(Set(windows.map(\.windowID)))
        let (extras, elements) = statusExtras()
        let own = getpid()
        let items = ItemMatcher.match(windows: windows, extras: extras, notch: notch, barHidden: barHidden).filter { $0.pid != own }
        return ScanResult(items: items, elements: elements, notch: notch, barWindows: WindowServerEvents.menuBarWindows(in: list))
    }

    /// Async wrapper so a slow app's accessibility replies never block the UI.
    static func scanInBackground(excluding ownWindows: Set<UInt32>, barHidden: Bool = false) async -> ScanResult {
        let notch = await MainActor.run { currentNotch() }
        return await Task.detached(priority: .userInitiated) { scan(excluding: ownWindows, notch: notch, barHidden: barHidden) }.value
    }

    static func debugDescription(excluding ownWindows: Set<UInt32>) -> String {
        var out = "AX trusted: \(AXIsProcessTrusted())\nown windows: \(ownWindows.sorted())\n\nwindows:\n"
        for w in statusWindows(in: CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []) { out += "  \(w.windowID) \(w.frame) onScreen=\(w.isOnScreen)\n" }
        out += "\nextras:\n"
        let started = Date()
        let extras = statusExtras().0
        let cold = Date().timeIntervalSince(started)
        let warmStart = Date()
        _ = statusExtras()
        out += "  (cold read \(Int(cold * 1000)) ms, warm \(Int(Date().timeIntervalSince(warmStart) * 1000)) ms, \(NSWorkspace.shared.runningApplications.count) apps)\n"
        for e in extras { out += "  \(e.frame) \(e.appName) pid=\(e.pid) [\(e.title)] \(e.identifier ?? "")\n" }
        out += "\nitems:\n"
        for i in scan(excluding: ownWindows, notch: currentNotch()).items { out += "  \(i.windowID.map(String.init) ?? "-") \(i.frame.minX) \(i.placement) \(i.displayName)\n" }
        return out
    }

    private static func statusWindows(in list: [[String: Any]]) -> [StatusWindow] {
        let own = getpid()
        return list.compactMap { w in
            // Wingbar's own panels (Left Wing, notch hover) sit at the same level.
            guard (w[kCGWindowOwnerPID as String] as? Int32) != own, !MenuBarState.isTransitionCopy(w),
                  (w[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.statusWindow)),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  // Status items on the main menu bar; popovers at this level are taller,
                  // and a collapsed divider is far wider than any real item.
                  // Too small to be an icon: privacy indicator dots and the like.
                  y == 0, height < 50, height >= 20, width >= 12, width < 1000,
                  let id = w[kCGWindowNumber as String] as? UInt32 else { return nil }
            return StatusWindow(windowID: id, frame: CGRect(x: x, y: y, width: width, height: height),
                                isOnScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    /// Apps found to have no menu bar icons, and when; most of ~100 running apps
    /// never have one. An icon that appears is a new window on the bar, so they are
    /// asked again just after one did, and otherwise only after `quietRecheck`.
    nonisolated(unsafe) private static var quietApps = [pid_t: Date]()
    /// Each app's icons from its last good read, reused when a read times out
    /// (busy apps, Electron ones especially) so their icons don't vanish.
    nonisolated(unsafe) private static var lastExtras = [pid_t: [(StatusExtra, AXUIElement)]]()
    private static let cacheLock = NSLock()
    private static let quietRecheck: TimeInterval = 300
    nonisolated(unsafe) private static var iconWindows = Set<UInt32>()
    nonisolated(unsafe) private static var iconAppearedAt = Date.distantPast

    private static func noteIcons(_ windows: Set<UInt32>) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if !windows.isSubset(of: iconWindows) { iconAppearedAt = Date() }
        iconWindows = windows
    }

    /// A just-launched app may not have made its icon yet; don't call it quiet.
    private static let launchGrace: TimeInterval = 20

    /// One timeout for every accessibility call Wingbar makes (the system
    /// default is ~6 s, long enough to stall the menu bar logic).
    static func setUpAccessibilityTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    /// Forget an app's cached state (it launched, or quit and its pid may be reused).
    static func forget(_ pid: pid_t) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        quietApps[pid] = nil
        lastExtras[pid] = nil
    }

    private static func statusExtras() -> ([StatusExtra], [AXUIElement]) {
        guard AXIsProcessTrusted() else { return ([], []) }
        let now = Date()
        // Wingbar's own items are left out: their windows are filtered out too,
        // and the counts must agree for order-based matching.
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != getpid() else { return false }
            cacheLock.lock(); defer { cacheLock.unlock() }
            guard let checked = quietApps[app.processIdentifier] else { return true }
            // Its app may answer a moment after the window is there, hence the 30 s.
            let isRecent = now.timeIntervalSince(iconAppearedAt) < 30
            return now.timeIntervalSince(checked) > (isRecent ? 8 : quietRecheck)
        }

        // Ask apps in parallel: one slow or hung app shouldn't hold up the rest.
        var results = [[(StatusExtra, AXUIElement)]](repeating: [], count: apps.count)
        let resultsLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let app = apps[i]
            let pid = app.processIdentifier
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, 0.25)
            var barRef: CFTypeRef?
            let barError = AXUIElementCopyAttributeValue(appElement, "AXExtrasMenuBar" as CFString, &barRef)
            let children: [AXUIElement]? = barError == .success
                ? (barRef as! AXUIElement?).flatMap { value($0, kAXChildrenAttribute) } : nil

            guard let children, !children.isEmpty else {
                cacheLock.lock(); defer { cacheLock.unlock() }
                let settled = now.timeIntervalSince(app.launchDate ?? .distantPast) > launchGrace
                switch barError {
                case .attributeUnsupported, .noValue, .success:
                    // Really no icons (yet). Quiet, unless it only just launched.
                    lastExtras[pid] = nil
                    if settled { quietApps[pid] = now }
                default:
                    // Timed out or busy: keep showing what it had.
                    if let cached = lastExtras[pid] {
                        resultsLock.lock(); results[i] = cached; resultsLock.unlock()
                    }
                }
                return
            }
            var found = [(StatusExtra, AXUIElement)]()
            for child in children {
                guard let frame = frame(of: child) else { continue }
                let title = [value(child, kAXTitleAttribute), value(child, kAXDescriptionAttribute)]
                    .compactMap { (s: String?) in s?.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty } ?? ""
                found.append((StatusExtra(
                    frame: frame, pid: pid,
                    appName: app.localizedName ?? "Unknown", bundleID: app.bundleIdentifier,
                    title: title, identifier: value(child, "AXIdentifier")), child))
            }
            cacheLock.lock()
            quietApps[pid] = nil
            // A partial read (a child's frame timed out) keeps the fuller cached one.
            if found.count < children.count, let cached = lastExtras[pid], cached.count == children.count {
                found = cached
            } else {
                lastExtras[pid] = found
            }
            cacheLock.unlock()
            resultsLock.lock(); results[i] = found; resultsLock.unlock()
        }
        let all = results.flatMap { $0 }
        return (all.map(\.0), all.map(\.1))
    }

    private static func value<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result as? T
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let p: AXValue = value(element, kAXPositionAttribute),
              let s: AXValue = value(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &origin)
        AXValueGetValue(s, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    /// Opens an item's menu through accessibility. Works for apps with a standard
    /// status menu, even hidden ones; Control Centre modules and apps with custom
    /// click handlers ignore it (they need a reveal + real click, Phase 2).
    @discardableResult
    /// `press` for use off the main actor (it blocks while the app's menu is open).
    nonisolated static func pressOffMain(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 30)
        let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        return error == .success || error == .cannotComplete
    }

    static func press(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 2)
        let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        // -25204 (cannot complete) often still opens the menu; treat it as sent.
        return error == .success || error == .cannotComplete
    }
}

/// Carries a value that's safe to use on another thread but isn't marked
/// Sendable (AXUIElement calls are thread-safe).
struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
