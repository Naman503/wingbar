import AppKit
import ScreenCaptureKit
import WingbarCore

/// Pictures of status items, captured from their windows (which exist even
/// under the notch or behind a collapsed divider) and kept on disk, so in
/// capture-once mode Screen Recording is only used for icons Wingbar hasn't
/// seen yet. Pictures include the menu bar's look, so light and dark are
/// stored separately. Without a picture, callers fall back to the app icon.
@MainActor
final class ItemImageCache {
    private var images: [String: NSImage] = [:]
    /// Keys known to have no picture on disk, so redraws don't re-read the disk.
    private var missing = Set<String>()
    private var capturing = false
    /// Items asked for while a capture was running; captured right after it.
    private var queued: [MenuBarItem] = []
    /// When an item's capture last came back empty (an icon that isn't drawn
    /// anywhere has nothing to capture); retried after `retryAfter`, not every scan.
    private var failedAt: [String: Date] = [:]
    private static let retryAfter: TimeInterval = 60
    /// When capture last failed for lack of permission; retried after a minute.
    private var deniedAt: Date?
    private let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Wingbar/Icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// "dark" or "light": captured pictures only match the bar they came from.
    var appearance = "dark"

    func image(for item: MenuBarItem) -> NSImage? {
        let key = cacheKey(item.id)
        if let image = images[key] { return image }
        guard !missing.contains(key) else { return nil }
        guard let data = try? Data(contentsOf: file(for: key)),
              let rep = NSBitmapImageRep(data: data) else {
            missing.insert(key)
            return nil
        }
        let image = NSImage(size: NSSize(width: CGFloat(rep.pixelsWide) / 2, height: CGFloat(rep.pixelsHigh) / 2))
        image.addRepresentation(rep)
        images[key] = image
        return image
    }

    /// Captures pictures as the mode allows. `force` re-captures everything once
    /// (the "Refresh Icon Pictures" button). Returns true if any size changed.
    @discardableResult
    func refresh(_ items: [MenuBarItem], prefs: WingPreferences, force: Bool = false) async -> Bool {
        // Screen Recording switched off in Settings: never capture, not even on request.
        guard prefs.screenRecordingEnabled else { return false }
        guard prefs.iconPictures != .off || force else { return false }
        let now = Date()
        let targets = items.filter { item in
            guard item.windowID != nil else { return false }
            if !force, let failed = failedAt[item.id], now.timeIntervalSince(failed) < Self.retryAfter { return false }
            if force || prefs.iconPictures == .live || prefs.liveItems.contains(item.id) { return true }
            // Capture once, and again if the saved picture no longer fits the icon
            // (its width changed, or an app's untitled icons swapped places).
            guard let saved = image(for: item) else { return true }
            return abs(saved.size.width - Self.contentWidth(windowWidth: .greatestFiniteMagnitude, iconWidth: item.frame.width)) > 1.5
        }
        return await capture(targets)
    }

    func clearDisk() {
        images.removeAll()
        missing.removeAll()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Icons macOS isn't showing come back at ~35% opacity. If even the most
    /// opaque pixel is that faint, scale opacity back up (premultiplied, so
    /// colours stay the same). nil when the picture isn't dimmed.
    static func undimmed(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var maxAlpha: UInt8 = 0
        for i in stride(from: 3, to: width * height * 4, by: 4) where pixels[i] > maxAlpha { maxAlpha = pixels[i] }
        guard maxAlpha > 20, maxAlpha < 160 else { return nil }
        let factor = 255 / Double(maxAlpha)
        for i in 0..<(width * height * 4) { pixels[i] = UInt8(min(255, Double(pixels[i]) * factor)) }
        return context.makeImage()
    }

    /// Hash of each picture's pixels, to skip re-saving unchanged ones.
    private var fingerprints: [String: Int] = [:]
    /// Last pixels of watched icons, and which of them changed in the last capture.
    private var watchedPixels: [String: Data] = [:]
    private var changedIDs = Set<String>()

    /// Re-takes these icons' pictures (Screen Recording permitting) and returns
    /// the ones that visibly changed since last time. A change is more than 2% of
    /// pixels differing, so anti-aliasing shimmer doesn't count; the first
    /// picture of an icon is never a change.
    func recaptureForChanges(_ items: [MenuBarItem], prefs: WingPreferences) async -> Set<String> {
        guard prefs.mayCapture else { return [] }
        changedIDs = []
        _ = await capture(items, watching: true)
        return changedIDs
    }

    private func noteWatched(_ id: String, _ image: CGImage) {
        guard let data = image.dataProvider?.data as Data? else { return }
        let key = cacheKey(id)
        defer { watchedPixels[key] = data }
        guard let old = watchedPixels[key] else { return }
        guard old.count == data.count else { changedIDs.insert(id); return }
        let step = 4 // compare RGBA pixels
        var differing = 0
        old.withUnsafeBytes { a in
            data.withUnsafeBytes { b in
                var i = 0
                while i + 3 < a.count {
                    if abs(Int(a[i]) - Int(b[i])) > 24 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 24
                        || abs(Int(a[i + 2]) - Int(b[i + 2])) > 24 || abs(Int(a[i + 3]) - Int(b[i + 3])) > 24 { differing += 1 }
                    i += step
                }
            }
        }
        if differing * 50 > data.count / step { changedIDs.insert(id) }
    }

    private func capture(_ targets: [MenuBarItem], watching: Bool = false) async -> Bool {
        guard !targets.isEmpty else { return false }
        guard !capturing else {
            queued.append(contentsOf: targets)
            return false
        }
        // Preflight can report false on macOS 26 even when capture works, so just try.
        if let deniedAt, Date().timeIntervalSince(deniedAt) < 60, !Permissions.shared.screenRecording { return false }
        capturing = true
        defer {
            capturing = false
            if !queued.isEmpty {
                let next = queued
                queued = []
                Task { await self.capture(next) }
            }
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            Diag.log("pictures.log", "no Screen Recording access: \(error.localizedDescription)")
            deniedAt = Date()
            return false
        }
        deniedAt = nil
        Permissions.shared.markScreenRecordingGranted()
        let windows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
        let scale: CGFloat = 2
        var resized = false
        for item in targets {
            guard let id = item.windowID, let window = windows[id] else {
                Diag.log("pictures.log", "\(item.displayName): window \(item.windowID.map(String.init) ?? "none") not offered for capture")
                failedAt[item.id] = Date()
                continue
            }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            let cg: CGImage
            do {
                cg = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            } catch {
                Diag.log("pictures.log", "\(item.displayName): capture failed: \(error.localizedDescription)")
                failedAt[item.id] = Date()
                continue
            }
            guard let raw = Self.crop(cg, windowWidth: window.frame.width, iconWidth: item.frame.width, scale: scale),
                  !Self.isBlank(raw) else {
                Diag.log("pictures.log", "\(item.displayName): captured \(cg.width)×\(cg.height) but it's empty (\(item.placement.rawValue), window \(Int(window.frame.minX)),\(Int(window.frame.width)) on screen: \(window.isOnScreen))")
                failedAt[item.id] = Date()
                continue
            }
            // macOS draws icons it's hiding (under the notch) dimmed; show them at full strength.
            let cropped = Self.undimmed(raw) ?? raw
            if watching { noteWatched(item.id, cropped) }
            // Live pictures are re-taken every few seconds but rarely change:
            // skip the redraw, PNG encoding and disk write when they're identical.
            let fingerprint = (cropped.dataProvider?.data as Data?)?.hashValue
            if let fingerprint, fingerprints[cacheKey(item.id)] == fingerprint, images[cacheKey(item.id)] != nil {
                failedAt[item.id] = nil
                continue
            }
            if let fingerprint { fingerprints[cacheKey(item.id)] = fingerprint }
            Diag.log("pictures.log", "\(item.displayName): saved picture \(cropped.width)×\(cropped.height)")
            failedAt[item.id] = nil
            missing.remove(cacheKey(item.id))
            let image = NSImage(cgImage: cropped, size: NSSize(width: CGFloat(cropped.width) / scale, height: CGFloat(cropped.height) / scale))
            let key = cacheKey(item.id)
            if images[key]?.size != image.size { resized = true }
            images[key] = image
            if let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) {
                try? png.write(to: file(for: key))
            }
        }
        return resized
    }

    private func cacheKey(_ id: String) -> String { "\(id)@\(appearance)" }

    private func file(for key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "@" || $0 == "-" ? $0 : "_" }
        return directory.appendingPathComponent(String(safe) + ".png")
    }

    /// The icon plus 2 pt a side, capped by the window.
    static func contentWidth(windowWidth: CGFloat, iconWidth: CGFloat) -> CGFloat {
        min(windowWidth, max(iconWidth + 4, 8))
    }

    /// The window includes the item's own padding; keep just the icon (plus 2 pt a
    /// side) so Wingbar's spacing setting decides the gaps.
    private static func crop(_ image: CGImage, windowWidth: CGFloat, iconWidth: CGFloat, scale: CGFloat) -> CGImage? {
        let width = contentWidth(windowWidth: windowWidth, iconWidth: iconWidth)
        let x = ((windowWidth - width) / 2 * scale).rounded()
        return image.cropping(to: CGRect(x: x, y: 0, width: (width * scale).rounded(), height: CGFloat(image.height)))
    }

    /// A capture taken mid-transition can come back empty; never cache that.
    /// The crop is redrawn into a buffer of known layout (RGBA, alpha last) so
    /// the check reads transparency, whatever byte order the capture used.
    private static func isBlank(_ image: CGImage) -> Bool {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return true }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var opaque = 0
        for p in stride(from: 3, to: width * height * 4, by: 4) where bytes[p] > 40 {
            opaque += 1
            if opaque > 6 { return false }
        }
        return true
    }
}
