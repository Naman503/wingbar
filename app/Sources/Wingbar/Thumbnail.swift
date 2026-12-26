import AppKit
import ImageIO
import QuickLookThumbnailing
import WingbarCore

/// Small previews, read off the main thread at the size they're drawn.
enum Thumbnail {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        // One or two at a time: decoding a full screenshot takes memory for a moment.
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// Big enough to fill `size`, whichever way round the picture is.
    static func make(_ url: URL, filling size: NSSize) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            var pixels = max(size.width, size.height) * 2
            if let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = about[kCGImagePropertyPixelWidth] as? CGFloat, let height = about[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0 {
                let scale = min(max(size.width * 2 / width, size.height * 2 / height), 1)
                pixels = min((max(width, height) * scale).rounded(.up), 1200)
            }
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(pixels),
            ] as CFDictionary)
            // A tall picture shows its top, where it's easiest to recognise.
            guard let image else { return nil }
            let shown = (CGFloat(image.width) * size.height / size.width).rounded()
            guard CGFloat(image.width) >= size.width, CGFloat(image.height) > shown else { return image }
            return image.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: shown)) ?? image
        }
    }

    /// The whole picture, no larger than `size` and never blown up.
    static func whole(_ url: URL, fitting size: NSSize) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = about[kCGImagePropertyPixelWidth] as? CGFloat, let height = about[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0 else { return nil }
            let scale = min(size.width * 2 / width, size.height * 2 / height, 1)
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(width, height) * scale),
            ] as CFDictionary)
        }
    }

    /// A file's picture or icon, made by macOS outside Wingbar's process.
    static func icon(_ url: URL, size: NSSize, done: @escaping @MainActor (CGImage?) -> Void) {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 2, representationTypes: .all)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { picture, _ in
            let image = picture?.cgImage
            DispatchQueue.main.async { MainActor.assumeIsolated { done(image) } }
        }
    }

    static func load(_ url: URL, filling size: NSSize, done: @escaping @MainActor (CGImage?) -> Void) -> Operation {
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation] in
            guard operation?.isCancelled == false else { return }
            let image = make(url, filling: size)
            DispatchQueue.main.async { [weak operation] in
                guard operation?.isCancelled != true else { return }
                MainActor.assumeIsolated { done(image) }
            }
        }
        queue.addOperation(operation)
        return operation
    }
}
