import AppKit
import QuartzCore
import SwiftUI

/// SwiftUI content drawn once, shown through Core Animation layers that move by themselves.
///
/// An animation that SwiftUI drives updates the window's view graph and lays out the whole window on every
/// frame. While a turn ran, the working label alone kept a core busy. The render server runs Core Animation
/// on its own, so these views cost the app nothing between frames. SwiftUI still draws their colors, with
/// the environment of the view that places them.
class LayerMotionView: NSView {
    /// The layers a subclass shows. Each places its geometry with the origin at the top left.
    struct Motion {
        /// Masks for the content. The content shows only where both let it through.
        var outer: CALayer?
        var inner: CALayer?
        /// Drawn over the content, inside both masks.
        var overlay: CALayer?
    }

    private let content = FlippedView()
    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private var overlay: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        content.wantsLayer = true
        // Hosting views size themselves with constraints by default, which would give the window a layout
        // engine. This one always fills its parent.
        host.sizingOptions = []
        content.addSubview(host)
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    /// Decoration only: clicks and hovering reach the views beneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    /// Draws `fill` under the moving layers, resolved in `environment`.
    func fill(_ fill: some View, in environment: EnvironmentValues) {
        host.rootView = AnyView(fill.environment(\.self, environment).accessibilityHidden(true))
    }

    override func layout() {
        super.layout()
        content.frame = bounds
        host.frame = content.bounds
        guard let outer = layer, let inner = content.layer else { return }
        let motion = layoutMotion(in: CGRect(origin: .zero, size: bounds.size), on: outer)
        outer.mask = motion.outer.map { fit($0, to: outer) }
        inner.mask = motion.inner.map { fit($0, to: inner) }
        if let layer = motion.overlay {
            let view = overlay ?? makeOverlay()
            view.frame = content.bounds
            if let root = view.layer { root.sublayers = [fit(layer, to: root)] }
        } else {
            overlay?.removeFromSuperview()
            overlay = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A layer AppKit makes again comes without the animations added to the old one.
        if window != nil { needsLayout = true }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Subclasses may place layers on whole pixels.
        needsLayout = true
    }

    /// Builds and animates the layers for `bounds`, on the clock of `host`. Subclasses override this.
    func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion { Motion() }

    private func makeOverlay() -> NSView {
        let view = FlippedView()
        view.wantsLayer = true
        content.addSubview(view)
        overlay = view
        return view
    }

    /// Spreads `layer` over all of `parent`.
    ///
    /// AppKit flips the layer of a layer-backed view so that its sublayers and mask share the view's
    /// coordinates, which for these views start at the top left. It sets the flip after layout, so reading
    /// it here would see a new layer's default.
    private func fit(_ layer: CALayer, to parent: CALayer) -> CALayer {
        layer.frame = parent.bounds
        return layer
    }
}

/// A view whose subviews and layers are placed from the top left, like SwiftUI's.
private class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

enum LayerMotion {
    /// The reference date, a phase all clock-driven animations share.
    static let clockEpoch = Date(timeIntervalSinceReferenceDate: 0)

    /// Repeats `animation` every `period` seconds, at the phase the wall clock gives it now.
    ///
    /// The SwiftUI animations these replace took their phase from the clock, so separate views stay in
    /// step. `epoch` is a time at which the phase was zero.
    static func repeating<A: CAAnimation>(_ animation: A, period: TimeInterval, on layer: CALayer, epoch: Date = clockEpoch) -> A {
        // Keep the render server free to follow the display and power
        // mode, including high-refresh screens during a sweep or orbit.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        animation.duration = period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        let phase = Date().timeIntervalSince(epoch).truncatingRemainder(dividingBy: period)
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - phase
        return animation
    }

    /// A keyframe animation of `keyPath` through `count` even steps of one period, which `value` gives
    /// for each fraction of it.
    static func keyframes(_ keyPath: String, count: Int, _ value: (Double) -> Any) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = (0...count).map { value(Double($0) / Double(count)) }
        animation.calculationMode = .linear
        return animation
    }

    /// A shape layer filled white, for use in masks.
    static func shape(_ path: CGPath, fillRule: CAShapeLayerFillRule = .nonZero) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.path = path
        shape.fillColor = .white
        shape.fillRule = fillRule
        return shape
    }

    /// A vertical white band `width` points wide that fades out to both sides, for use in masks.
    static func band(width: CGFloat, height: CGFloat) -> CAGradientLayer {
        let band = CAGradientLayer()
        band.colors = [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        return band
    }
}
