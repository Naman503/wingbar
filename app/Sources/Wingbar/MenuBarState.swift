import AppKit
import ApplicationServices

/// Facts about the system menu bar that decide where the Left Wing can go.
@MainActor
enum MenuBarState {
    /// Last good menu width per app, for when a read times out (a busy app),
    /// so the Left Wing doesn't vanish for a second.
    private static var lastMenusMaxX = [pid_t: CGFloat]()

    /// Called on the main thread when a background read finds a new width for
    /// the front app's menus.
    static var onMenusMaxXChange: (() -> Void)?
    private static var reading = Set<pid_t>()

    /// Right edge of the frontmost app's menus (File, Edit, …), or nil if not
    /// known yet. Never waits on the app: asking a busy app over accessibility
    /// can take 200 ms, which held up everything else (a Space change, the
    /// Left Wing hiding). The answer is read in the background and reported
    /// through `onMenusMaxXChange`; until then the last known value is used.
    /// `reading` false: only asks an app whose width isn't known yet. Every
    /// question makes the front app answer, so there's none while the bar is hidden.
    static func appMenusMaxX(reading isWanted: Bool = true) -> CGFloat? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        // Our own menus can't be read through accessibility from our main thread
        // (it would be answering itself), so measure them from their titles.
        if app.processIdentifier == getpid() { return ownMenusMaxX() }
        guard AXIsProcessTrusted() else { return nil }
        let pid = app.processIdentifier
        if isWanted || lastMenusMaxX[pid] == nil, !reading.contains(pid) {
            reading.insert(pid)
            Task.detached(priority: .userInitiated) {
                let width = readMenusMaxX(pid)
                await MainActor.run {
                    reading.remove(pid)
                    guard let width, width != lastMenusMaxX[pid] else { return }
                    lastMenusMaxX[pid] = width
                    onMenusMaxXChange?()
                }
            }
        }
        return lastMenusMaxX[pid]
    }

    nonisolated private static func readMenusMaxX(_ pid: pid_t) -> CGFloat? {
        let app = NSRunningApplication(processIdentifier: pid)
        guard app != nil else { return nil }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.2)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let items = children as? [AXUIElement] else { return nil }
        return items.compactMap(frame).filter { $0.width > 0 && $0.minY < 50 }.map(\.maxX).max()
    }

    /// Apple menu plus Wingbar's own menu titles, as the menu bar lays them out.
    private static func ownMenusMaxX() -> CGFloat {
        let font = NSFont.menuBarFont(ofSize: 0)
        let titles = NSApp.mainMenu?.items.map(\.title) ?? []
        let bold = NSFont.boldSystemFont(ofSize: font.pointSize)
        let widths = titles.enumerated().map { i, title in
            (title as NSString).size(withAttributes: [.font: i == 0 ? bold : font]).width + 22
        }
        return 46 + widths.reduce(0, +)
    }

    /// True when the menu bar hides itself until the pointer reaches the top:
    /// a full-screen app is in front, or "Automatically hide and show the menu bar" is on.
    static func isAutoHiding() -> Bool {
        UserDefaults.standard.bool(forKey: "_HIHideMenuBar") || (spaceIsFullScreen() ?? isFrontWindowFullScreen())
    }

    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias CopySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static let copySpaces: (connection: Int32, copy: CopySpacesFn)? = {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let conn = dlsym(lib, "SLSMainConnectionID"), let copy = dlsym(lib, "SLSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(conn, to: ConnectionFn.self)(), unsafeBitCast(copy, to: CopySpacesFn.self))
    }()

    private static var screenUUID: (id: UInt32, uuid: String)?

    /// Whether the Space showing on the notched screen is a full-screen app's
    /// (type 4), straight from the window server; nil if it can't be read.
    /// Unlike the front app, this is already right when a Space change is reported.
    static func spaceIsFullScreen() -> Bool? {
        guard let copySpaces, let raw = copySpaces.copy(copySpaces.connection)?.takeRetainedValue(),
              let displays = raw as? [[String: Any]], !displays.isEmpty else { return nil }
        let screen = NSScreen.screens.first { $0.auxiliaryTopLeftArea != nil } ?? NSScreen.screens.first
        let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        if id != screenUUID?.id {
            screenUUID = id.flatMap { id in
                CGDisplayCreateUUIDFromDisplayID(id).map { (id, CFUUIDCreateString(nil, $0.takeRetainedValue()) as String) }
            }
        }
        let uuid = screenUUID?.uuid
        let display = displays.first { ($0["Display Identifier"] as? String) == uuid }
            ?? displays.first { ($0["Display Identifier"] as? String) == "Main" } ?? displays[0]
        guard let current = display["Current Space"] as? [String: Any], let type = current["type"] as? Int else { return nil }
        return type == 4
    }

    /// Whether any status icon is drawn this instant, i.e. the bar is showing.
    /// The Dock draws copies of windows (Wingbar's panels, the bar's icons) while
    /// it animates a Space switch; they sit at the icons' level and size. The
    /// icon scanner skips them (they'd be paired with the wrong icons).
    nonisolated static func isTransitionCopy(_ window: [String: Any]) -> Bool {
        (window[kCGWindowOwnerName as String] as? String) == "Dock"
    }

    /// Whether any status icon is drawn this instant, i.e. the bar is showing
    /// (or sliding with its desktop during a swipe).
    static func statusIconsDrawn() -> Bool { !statusIconFrames().isEmpty }

    /// Whether the bar is showing in its place, not sliding past with a desktop:
    /// its rightmost icon (the clock) is at the screen's right edge. In full
    /// screen only this counts as the bar being there.
    static func barInPlace() -> Bool {
        guard let right = statusIconFrames().map(\.maxX).max(), let screen = NSScreen.screens.first else { return false }
        return abs(right - screen.frame.width) < 40
    }

    /// Frames of the status icons drawn right now. Leaves out Wingbar's own
    /// panels and the Dock's copies of them: while Spaces are swiped the Dock
    /// draws a copy of each desktop's Left Wing at this same level and size, and
    /// taking those for the bar made Wingbar react to its own reflection. (Between
    /// two full-screen apps macOS shows no status icons at all.)
    private static func statusIconFrames() -> [CGRect] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let own = getpid()
        return list.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) != own, !isTransitionCopy(w),
                  (w[kCGWindowLayer as String] as? Int) == statusLevel,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], b["Y"] == 0, let width = b["Width"], let height = b["Height"],
                  // At the very top, bar height, icon width (overlays other apps
                  // put at this level, like a reading bar, are wider).
                  height < 60, height >= 20, width <= 400 else { return nil }
            return CGRect(x: x, y: 0, width: width, height: height)
        }
    }

    /// The windows that make `statusIconsDrawn()` true, for the log.
    static func drawnStatusWindows() -> String {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let level = Int(CGWindowLevelForKey(.statusWindow)), own = getpid()
        return list.compactMap { w -> String? in
            guard (w[kCGWindowOwnerPID as String] as? Int32) != own, !isTransitionCopy(w), (w[kCGWindowLayer as String] as? Int) == level,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], b["Y"] == 0,
                  (b["Height"] ?? 0) < 60, (b["Height"] ?? 0) >= 20, (b["Width"] ?? 0) <= 400 else { return nil }
            return "\(w[kCGWindowOwnerName as String] as? String ?? "?") \(Int(b["Width"] ?? 0))×\(Int(b["Height"] ?? 0)) at x \(Int(b["X"] ?? 0))"
        }.prefix(4).joined(separator: ", ")
    }

    /// Whether a menu is open anywhere (a menu bar menu or a status item's menu):
    /// the bar stays put then, even with the pointer below it.
    static func isMenuOpen() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.contains { ($0[kCGWindowLayer as String] as? Int).map { $0 >= menuLevel && $0 < menuLevel + 10 } ?? false }
    }

    /// How far down from the top the slid-in area reaches in a full-screen app:
    /// the menu bar plus the app's own toolbar, which slides down with it (e.g.
    /// Brave's tab strip). macOS keeps the bar while the pointer is over either.
    static func revealedHeight(minimum: CGFloat) -> CGFloat {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let barLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let heights = list.compactMap { w -> CGFloat? in
            guard let layer = w[kCGWindowLayer as String] as? Int, layer > barLevel, layer <= barLevel + 3,
                  (w[kCGWindowOwnerPID as String] as? Int32) != getpid(),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], b["Y"] == 0,
                  let width = b["Width"], width > 600 else { return nil }
            return b["Height"]
        }
        return max(minimum, heights.max() ?? 0)
    }

    /// Whether the menu bar is showing. On a normal desktop it always is; when it
    /// hides itself, only while it has slid down (status icons are drawn then).
    static func isMenuBarVisible() -> Bool {
        isAutoHiding() ? statusIconsDrawn() : true
    }

    /// The window server keeps reporting the menu bar window in full-screen
    /// Spaces on notched Macs, so ask the front app's window directly.
    static func isFrontWindowFullScreen() -> Bool {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.2)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return false }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, "AXFullScreen" as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    nonisolated private static func frame(_ element: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
