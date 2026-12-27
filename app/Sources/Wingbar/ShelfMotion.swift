import AppKit
import QuartzCore

/// The shelf's movements. Core Animation plays them outside Wingbar's process,
/// so they stay smooth on a busy Mac and cost nothing once they end.
@MainActor
enum Motion {
    static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// macOS plays short animations at 60 frames a second unless asked for all a ProMotion display can do.
    private static let smooth = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    /// Moves and sizes a view with Core Animation, from where it is seen to be now. (AppKit's
    /// own frame animation runs on the main thread, and stutters when the Mac is busy.)
    static func move(_ view: NSView, to frame: NSRect, response: Double = 0.3) {
        guard view.frame != frame else { return }
        guard let layer = view.layer, !isReduced else { return view.frame = frame }
        let seen = layer.presentation() ?? layer, position = seen.position, bounds = seen.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = frame
        CATransaction.commit()
        layer.add(spring("position", from: position, to: layer.position, response: response, damping: 0.95), forKey: "move")
        layer.add(spring("bounds", from: bounds, to: layer.bounds, response: response, damping: 0.95), forKey: "size")
    }

    static func spring(_ key: String, from: Any?, to: Any?, response: Double = 0.34, damping: Double = 0.8, delay: Double = 0) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: key)
        spring.fromValue = from
        spring.toValue = to
        spring.mass = 1
        spring.stiffness = pow(2 * .pi / response, 2)
        spring.damping = 4 * .pi * damping / response
        spring.duration = spring.settlingDuration
        spring.beginTime = delay > 0 ? CACurrentMediaTime() + delay : 0
        spring.fillMode = .backwards
        spring.preferredFrameRateRange = smooth
        return spring
    }

    static func ease(_ key: String, from: Any?, to: Any?, duration: Double, delay: Double = 0, curve: CAMediaTimingFunctionName = .easeOut) -> CABasicAnimation {
        let ease = CABasicAnimation(keyPath: key)
        ease.fromValue = from
        ease.toValue = to
        ease.duration = duration
        ease.timingFunction = CAMediaTimingFunction(name: curve)
        ease.beginTime = delay > 0 ? CACurrentMediaTime() + delay : 0
        ease.fillMode = .backwards
        ease.preferredFrameRateRange = smooth
        return ease
    }

    /// `scale` around the middle of a view's layer, wherever AppKit anchors it.
    static func scaled(_ layer: CALayer, by scale: CGFloat) -> CATransform3D {
        let x = layer.bounds.width * (0.5 - layer.anchorPoint.x), y = layer.bounds.height * (0.5 - layer.anchorPoint.y)
        return CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), scale, scale, 1), -x, -y, 0)
    }

    static func scale(_ layer: CALayer?, to scale: CGFloat, response: Double = 0.28, damping: Double = 0.7) {
        guard let layer else { return }
        let target = scaled(layer, by: scale), now = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard !isReduced else { return }
        layer.add(spring("transform", from: now, to: target, response: response, damping: damping), forKey: "scale")
    }

    /// Fades and grows into place.
    static func appear(_ layer: CALayer?, delay: Double) {
        guard let layer, !isReduced else { return }
        layer.add(ease("opacity", from: 0, to: 1, duration: 0.16, delay: delay), forKey: "appear")
        layer.add(spring("transform", from: scaled(layer, by: 0.82), to: layer.transform, response: 0.36, damping: 0.72, delay: delay), forKey: "grow")
    }
}

/// Black, and part of the notch: it hangs from the top edge with corners that
/// curve outwards there, and grows out of the notch and back into it.
final class NotchShape: NSView {
    /// How far the outward corners reach on each side.
    static let flare: CGFloat = 10
    private let shape = CAShapeLayer()
    private let edge = CAShapeLayer()

    /// `size`: the full window, flares included. `start`: the size it grows from.
    init(size: NSSize, content: NSView) {
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let path = Self.path(size, in: size)
        shape.path = path
        layer?.mask = shape
        edge.path = path
        edge.fillColor = nil
        // Half of it is masked away. Keeps the outline readable over dark windows.
        edge.strokeColor = NSColor(white: 1, alpha: 0.16).cgColor
        edge.lineWidth = 2
        addSubview(content)
        layer?.addSublayer(edge)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Hanging from the top middle of `whole`. Always the same number of points, so one size turns into another.
    static func path(_ size: NSSize, in whole: NSSize) -> CGPath {
        let height = max(size.height, 1), left = (whole.width - size.width) / 2, right = left + size.width
        let top = whole.height, bottom = top - height
        let out = min(flare, height / 2), round = min(20, height - out)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: top))
        path.addQuadCurve(to: CGPoint(x: left + flare, y: top - out), control: CGPoint(x: left + flare, y: top))
        path.addLine(to: CGPoint(x: left + flare, y: bottom + round))
        path.addQuadCurve(to: CGPoint(x: left + flare + round, y: bottom), control: CGPoint(x: left + flare, y: bottom))
        path.addLine(to: CGPoint(x: right - flare - round, y: bottom))
        path.addQuadCurve(to: CGPoint(x: right - flare, y: bottom + round), control: CGPoint(x: right - flare, y: bottom))
        path.addLine(to: CGPoint(x: right - flare, y: top - out))
        path.addQuadCurve(to: CGPoint(x: right, y: top), control: CGPoint(x: right - flare, y: top))
        path.closeSubpath()
        return path
    }

    func grow(from start: NSSize) {
        guard !Motion.isReduced else { return }
        // No bounce here: past its full size it would be cut off by the window.
        let from = Self.path(start, in: bounds.size)
        for layer in [shape, edge] { layer.add(Motion.spring("path", from: from, to: layer.path, response: 0.34, damping: 1), forKey: "grow") }
    }

    /// How much of it is seen now, also halfway through growing or folding away.
    var shownSize: NSSize { (shape.presentation()?.path ?? shape.path)?.boundingBoxOfPath.size ?? bounds.size }

    func shrink(to end: NSSize, done: @escaping @MainActor () -> Void) {
        guard !Motion.isReduced else { return done() }
        let path = Self.path(end, in: bounds.size)
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
        for layer in [shape, edge] {
            let from = layer.presentation()?.path ?? layer.path
            layer.removeAllAnimations()
            CATransaction.setDisableActions(true)
            layer.path = path
            layer.add(Motion.ease("path", from: from, to: path, duration: 0.2, curve: .easeInEaseOut), forKey: "shrink")
        }
        for content in subviews {
            content.layer?.opacity = 0
            content.layer?.add(Motion.ease("opacity", from: 1, to: 0, duration: 0.1), forKey: "fade")
        }
        CATransaction.commit()
    }
}
