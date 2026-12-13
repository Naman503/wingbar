import AppKit
import ApplicationServices

/// Moves a status item's popup (a popover or panel window its app opened) so it
/// hangs right below the Left Wing icon that opened it, as it would below the
/// real icon. Menus aren't moved here: those are drawn by Wingbar itself
/// (MenuMirror) and already open under the icon.
@MainActor
enum PopupPlacer {
    /// Waits up to `timeout` for the app to open a window that wasn't in
    /// `baseline`, then moves it under `anchor` (screen coordinates).
    /// Returns whether a new window appeared at all.
    @discardableResult
    static func placeNewWindow(of pid: pid_t, baseline: Set<Int>, under anchor: NSRect, timeout: Duration = .milliseconds(800)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let window = newWindow(of: pid, baseline: baseline) {
                // Menus can't be moved by other apps; they open at the real icon.
                if !window.isMenu { move(window.frame, of: pid, under: anchor) }
                return true
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    /// The largest on-screen window of `pid` not in `baseline` (window-list coordinates).
    private static func newWindow(of pid: pid_t, baseline: Set<Int>) -> (frame: CGRect, isMenu: Bool)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.compactMap { w -> (frame: CGRect, isMenu: Bool)? in
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  let id = w[kCGWindowNumber as String] as? Int, !baseline.contains(id),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                  width > 40, height > 30 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            return (CGRect(x: x, y: y, width: width, height: height), layer >= menuLevel && layer < menuLevel + 10)
        }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    private static func move(_ frame: CGRect, of pid: pid_t, under anchor: NSRect) {
        guard let screen = NSScreen.screens.first else { return }
        var x = anchor.midX - frame.width / 2
        x = min(max(x, screen.frame.minX + 6), screen.frame.maxX - frame.width - 6)
        guard abs(x - frame.minX) > 2 else { return } // already there
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement],
              let window = windows.first(where: { matches($0, frame) }) else {
            Diag.log("wing.log", "popup of pid \(pid) isn't reachable through Accessibility; left where the app put it")
            return
        }
        var origin = CGPoint(x: x, y: frame.minY)
        guard let position = AXValueCreate(.cgPoint, &origin),
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) == .success else {
            Diag.log("wing.log", "popup of pid \(pid) can't be moved; left where the app put it")
            return
        }
    }

    private static func matches(_ window: AXUIElement, _ frame: CGRect) -> Bool {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success else { return false }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return abs(origin.x - frame.minX) < 3 && abs(origin.y - frame.minY) < 3 && abs(size.width - frame.width) < 3
    }
}
