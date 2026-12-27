import CoreGraphics
import Foundation

/// Signals straight from the window server, so Wingbar reacts when something
/// happens instead of noticing it on its next check. These are private and
/// undocumented (event numbers found by testing on macOS 26.6), so every
/// function is looked up at runtime: if one is missing, nothing is registered
/// and the regular timers carry on as before.
///
/// Measured on macOS 26.6 (with an automated swipe/reveal test):
/// - 815 / 816: a watched window became visible / hidden. Watching the menu
///   bar's own windows, 815 arrives the moment the bar appears (a full-screen
///   reveal, or the start of a swipe between full-screen apps) and 816 when it
///   goes, both a few ms before the bar is drawn or removed.
/// - 1508 arrives ~30 ms before a hidden menu bar slides down.
/// - 1401 arrives when the active Space has changed: at the END of a swipe
///   (~1 s after it starts), with the new Space's bar already final.
enum WindowServerEvents {
    enum Event: UInt32, CaseIterable {
        case barWindowShown = 815
        case barWindowHidden = 816
        case menuBarWillShow = 1508
        case activeSpaceChanged = 1401
    }

    private typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterFn = @convention(c) (NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias RequestFn = @convention(c) (Int32, UnsafePointer<UInt32>, Int32) -> Int32

    nonisolated(unsafe) private static var handler: (@MainActor (Event) -> Void)?
    nonisolated(unsafe) private static var request: RequestFn?
    nonisolated(unsafe) private static var connection: Int32 = 0
    nonisolated(unsafe) private static var watched: [UInt32] = []

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    /// Starts delivering events to `handler` on the main thread. Returns the events
    /// that registered (empty when the private API isn't available).
    @MainActor @discardableResult
    static func start(_ handler: @escaping @MainActor (Event) -> Void) -> [Event] {
        guard Self.handler == nil, let skyLight, let sym = dlsym(skyLight, "SLSRegisterNotifyProc") else { return [] }
        Self.handler = handler
        if let conn = dlsym(skyLight, "SLSMainConnectionID"), let req = dlsym(skyLight, "SLSRequestNotificationsForWindows") {
            connection = unsafeBitCast(conn, to: ConnectionFn.self)()
            request = unsafeBitCast(req, to: RequestFn.self)
        }
        let register = unsafeBitCast(sym, to: RegisterFn.self)
        let proc: NotifyProc = { type, _, _, _ in
            guard let event = Event(rawValue: type) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { WindowServerEvents.handler?(event) } }
        }
        var events = Event.allCases.filter { register(proc, $0.rawValue, nil) == 0 }
        // The bar's show/hide events only come for windows we ask about.
        if request == nil { events.removeAll { $0 == .barWindowShown || $0 == .barWindowHidden } }
        // Without the window watch, the bar's show/hide events don't come.
        if !watchMenuBarWindows() { events.removeAll { $0 == .barWindowShown || $0 == .barWindowHidden } }
        return events
    }

    /// Asks for show/hide events on the menu bar's windows (its own, and every
    /// status icon's). Icons come and go with apps, so call again after scans;
    /// it only talks to the window server when the set changed. `known`: found by a
    /// scan in the background, so the list isn't read again here.
    @MainActor @discardableResult
    static func watchMenuBarWindows(_ known: [UInt32]? = nil) -> Bool {
        guard let request else { return false }
        let ids = known ?? menuBarWindows(in: CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
        guard ids != watched, !ids.isEmpty else { return !watched.isEmpty }
        let result = ids.withUnsafeBufferPointer { request(connection, $0.baseAddress!, Int32(ids.count)) }
        guard result == 0 else { return false }
        watched = ids
        return true
    }

    static func menuBarWindows(in list: [[String: Any]]) -> [UInt32] {
        let own = getpid()
        // Only windows that really are part of the bar: at the top, bar height.
        // Other apps put overlays at this level too (Earshot's reading bar), and
        // those showing must not count as the menu bar appearing.
        return list.compactMap { w -> UInt32? in
            guard (w[kCGWindowOwnerPID as String] as? Int32) != own,
                  (w[kCGWindowOwnerName as String] as? String) != "Dock", // Space-switch copies
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 24 || layer == 25,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], b["Y"] == 0, (b["Height"] ?? 99) < 60,
                  let id = w[kCGWindowNumber as String] as? Int else { return nil }
            return UInt32(id)
        }.sorted()
    }
}
