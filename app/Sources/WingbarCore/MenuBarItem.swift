import CoreGraphics

/// A status-item window from the window list (layer 25, on the menu bar).
/// On macOS 26 every one of these is owned by Control Centre, so the window
/// alone does not say which app the item belongs to.
public struct StatusWindow: Equatable, Sendable {
    public let windowID: UInt32
    public let frame: CGRect
    public let isOnScreen: Bool

    public init(windowID: UInt32, frame: CGRect, isOnScreen: Bool) {
        self.windowID = windowID
        self.frame = frame
        self.isOnScreen = isOnScreen
    }
}

/// A child of some app's accessibility "extras menu bar": one status item, with
/// its real owner. Its frame is the icon, inset a few points inside the window.
public struct StatusExtra: Equatable, Sendable {
    public let frame: CGRect
    public let pid: Int32
    public let appName: String
    public let bundleID: String?
    public let title: String
    public let identifier: String?

    public init(frame: CGRect, pid: Int32, appName: String, bundleID: String?, title: String, identifier: String?) {
        self.frame = frame
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.title = title
        self.identifier = identifier
    }
}

/// Why an item is or isn't drawn.
public enum ItemPlacement: String, Sendable, CaseIterable {
    /// Drawn in the menu bar.
    case visible
    /// Has a window, but it sits under the notch, so macOS doesn't draw it.
    case underNotch
    /// Has a window that macOS keeps off screen for another reason (e.g. app menus overlap it).
    case offScreen
    /// macOS couldn't fit it at all: no window on the bar, only an off-screen AX element.
    case parked
}

public struct MenuBarItem: Identifiable, Equatable, Sendable {
    /// Stable across launches: app + fixed item identifier + occurrence index.
    public let id: String
    public let windowID: UInt32?
    public let frame: CGRect
    public let pid: Int32
    public let appName: String
    public let bundleID: String?
    public let title: String
    public let identifier: String?
    public let placement: ItemPlacement
    /// Index into the `extras` array the item was built from (to find its AX element).
    public let extraIndex: Int?

    public var displayName: String {
        // Apple's items all belong to Control Centre or SystemUIServer; their title says what they are.
        if bundleID?.hasPrefix("com.apple.") == true, !title.isEmpty { return title }
        return title.isEmpty || title == appName ? appName : "\(appName) – \(title)"
    }
}

public enum ItemMatcher {
    /// Builds the item list from AX extras, which always have the real position.
    /// Right after the bar changes, the window list can still report old frames,
    /// so a window is only used for its ID and on-screen flag (see pairByOrder and
    /// pairByOverlap for how one is chosen). Every status item has an AX element,
    /// so leftover windows are stale entries; they're listed (as "Unknown") only
    /// when there are no extras at all, i.e. without Accessibility permission.
    ///
    /// `barHidden`: the bar isn't drawn (a full-screen app), so no window is on
    /// screen and that says nothing about an icon; only its position counts.
    public static func match(windows: [StatusWindow], extras: [StatusExtra], notch: NotchGeometry?, barHidden: Bool = false) -> [MenuBarItem] {
        var items = [MenuBarItem]()
        var seen = [String: Int]()

        func makeID(_ extra: StatusExtra?) -> String {
            // Titles can be live values ("47%"), so only fixed identity goes in the ID;
            // an app's untitled items are told apart by their order.
            let base = "\(extra?.bundleID ?? extra?.appName ?? "unknown")|\(extra?.identifier ?? "")"
            let n = seen[base, default: 0]
            seen[base] = n + 1
            return n == 0 ? base : "\(base)#\(n)"
        }

        let menuBarHeight: CGFloat = 50
        let onBar = extras.indices.filter { extras[$0].frame.width > 0 && extras[$0].frame.midY < menuBarHeight }
        let windowFor = pairByOrder(onBar, extras, windows) ?? pairByOverlap(onBar, extras, windows)

        for (i, extra) in extras.enumerated() where extra.frame.width > 0 {
            let window = windowFor[i]

            let placement: ItemPlacement
            if extra.frame.minY >= menuBarHeight {
                // macOS parks items it can't fit below the bar, with no window.
                placement = .parked
            } else if let screen = notch?.screenFrame, extra.frame.maxX <= screen.minX || extra.frame.minX >= screen.maxX {
                placement = .offScreen
            } else if notch?.isUnderNotch(extra.frame) == true {
                placement = .underNotch
            } else if let span = notch?.notchSpan, extra.frame.maxX <= span.lowerBound {
                // Status icons are never drawn left of the notch, whatever the window says.
                placement = .offScreen
            } else if !barHidden, window?.isOnScreen == false {
                placement = .offScreen
            } else {
                placement = .visible
            }
            items.append(MenuBarItem(
                id: makeID(extra), windowID: window?.windowID, frame: extra.frame,
                pid: extra.pid, appName: extra.appName, bundleID: extra.bundleID,
                title: extra.title, identifier: extra.identifier,
                placement: placement, extraIndex: i))
        }
        for window in windows where extras.isEmpty && window.isOnScreen {
            items.append(MenuBarItem(
                id: makeID(nil), windowID: window.windowID, frame: window.frame,
                pid: 0, appName: "Unknown", bundleID: nil, title: "", identifier: nil,
                placement: notch?.isUnderNotch(window.frame) == true ? .underNotch : .visible, extraIndex: nil))
        }
        return items.sorted { a, b in
            (a.placement == .parked ? 1 : 0, a.frame.minX) < (b.placement == .parked ? 1 : 0, b.frame.minX)
        }
    }

    /// A window fits an icon when it's at least as wide and adds no more than
    /// the item's own padding (AX gives the icon, the window includes padding).
    static func widthsAgree(_ window: StatusWindow, _ extra: StatusExtra) -> Bool {
        let extraPadding = window.frame.width - extra.frame.width
        return extraPadding >= -2 && extraPadding <= 30
    }

    /// Right after the bar re-lays out, window frames lag behind but their
    /// left-to-right order doesn't. When every icon has a window and each pair's
    /// widths agree, order is the most reliable pairing.
    static func pairByOrder(_ onBar: [Int], _ extras: [StatusExtra], _ windows: [StatusWindow]) -> [Int: StatusWindow]? {
        guard !onBar.isEmpty, onBar.count == windows.count else { return nil }
        let sortedExtras = onBar.sorted { extras[$0].frame.minX < extras[$1].frame.minX }
        let sortedWindows = windows.sorted { $0.frame.minX < $1.frame.minX }
        let pairs = zip(sortedExtras, sortedWindows)
        guard pairs.allSatisfy({ widthsAgree($1, extras[$0]) }) else { return nil }
        return Dictionary(uniqueKeysWithValues: pairs.map { ($0, $1) })
    }

    /// Otherwise: each window goes to the icon it overlaps most, among windows of
    /// a fitting width, best pairs first.
    static func pairByOverlap(_ onBar: [Int], _ extras: [StatusExtra], _ windows: [StatusWindow]) -> [Int: StatusWindow] {
        var candidates = [(score: CGFloat, extra: Int, window: Int)]()
        for i in onBar {
            for (j, window) in windows.enumerated() where widthsAgree(window, extras[i]) {
                let overlap = min(window.frame.maxX, extras[i].frame.maxX) - max(window.frame.minX, extras[i].frame.minX)
                if overlap > 0 { candidates.append((overlap - abs(window.frame.midX - extras[i].frame.midX) * 0.1, i, j)) }
            }
        }
        var result = [Int: StatusWindow]()
        var usedWindows = Set<Int>()
        for candidate in candidates.sorted(by: { $0.score > $1.score })
        where result[candidate.extra] == nil && !usedWindows.contains(candidate.window) {
            result[candidate.extra] = windows[candidate.window]
            usedWindows.insert(candidate.window)
        }
        return result
    }
}
