import AppKit
import SwiftUI

/// The same projected ellipse, period and angular easing as the CLI's orbit mark.
struct OrbitLogo: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.scenePhase) private var scene
    @State private var start = Date()
    @State private var pointer: CGPoint?
    static let mark = OrbitMark(major: 32, ring: 2.8, planet: 5.4, clearance: 2.4)

    var body: some View {
        LogoLayers(start: start, moving: motion != nil, paused: scene != .active, pointer: motion == nil ? nil : pointer)
            .frame(width: 66, height: 66)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): pointer = location
                case .ended: pointer = nil
                }
            }.accessibilityHidden(true)
    }
}

/// The logo, its planet and glint moved by Core Animation, and a glow under the pointer drawn by SwiftUI.
private struct LogoLayers: NSViewRepresentable {
    /// When the planet left the still logo's place.
    let start: Date
    let moving: Bool
    /// Holds a moving logo where it is.
    let paused: Bool
    let pointer: CGPoint?

    func makeNSView(context: Context) -> LogoView { LogoView() }

    func updateNSView(_ view: LogoView, context: Context) {
        view.fill(ZStack {
            Color.primary.opacity(0.76)
            if let pointer {
                GeometryReader { geometry in
                    RadialGradient(colors: [.primary, .clear],
                                   center: UnitPoint(x: pointer.x / max(1, geometry.size.width), y: pointer.y / max(1, geometry.size.height)),
                                   startRadius: 0, endRadius: 14)
                }
            }
        }, in: context.environment)
        view.show(start: start, moving: moving, paused: paused, glint: Color.primary.resolve(in: context.environment).cgColor)
    }

    final class LogoView: LayerMotionView {
        /// Seconds per orbit, and per pass of the glint followed by its quiet interval.
        private static let orbit: TimeInterval = 4.4
        private static let glint: TimeInterval = 2
        private var start = Date()
        private var moving = false
        private var paused = false
        private var glint = CGColor(gray: 1, alpha: 1)

        func show(start: Date, moving: Bool, paused: Bool, glint: CGColor) {
            if start != self.start || moving != self.moving || glint != self.glint { needsLayout = true }
            self.start = start
            self.moving = moving
            self.glint = glint
            guard paused != self.paused, let layer else { return }
            self.paused = paused
            if paused {
                // Hold the frame on screen, as a paused timeline did.
                layer.timeOffset = layer.convertTime(CACurrentMediaTime(), from: nil)
                layer.speed = 0
            } else {
                // Resume in step with the clock.
                layer.speed = 1
                layer.timeOffset = 0
                needsLayout = true
            }
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            let mask = CALayer()
            for part in OrbitLogo.mark.layers(in: bounds, angle: OrbitMark.angle(after: 0, period: Self.orbit),
                                              period: moving ? Self.orbit : nil, epoch: start, on: host) {
                mask.addSublayer(part)
            }
            guard moving, bounds.width > 0, bounds.height > 0 else { return Motion(outer: mask) }
            // One diagonal pass followed by a quiet interval, like the CLI glint: the band's center runs
            // from 18 points before the corner at 75 points a second.
            let pass = CAGradientLayer()
            pass.frame = bounds
            pass.colors = [glint.copy(alpha: 0) ?? glint, glint, glint.copy(alpha: 0) ?? glint]
            func unit(_ offset: CGFloat, _ sweep: CGFloat) -> CGPoint {
                CGPoint(x: (sweep + offset) / bounds.width, y: (sweep + offset) / bounds.height)
            }
            let start = -18.0, end = -18 + 75 * Self.glint
            pass.startPoint = unit(-10, start)
            pass.endPoint = unit(10, start)
            for (key, offset) in [("startPoint", -10.0), ("endPoint", 10.0)] {
                let sweep = CABasicAnimation(keyPath: key)
                sweep.fromValue = unit(offset, start)
                sweep.toValue = unit(offset, end)
                pass.add(LayerMotion.repeating(sweep, period: Self.glint, on: host, epoch: self.start), forKey: key)
            }
            return Motion(outer: mask, overlay: pass)
        }
    }
}

/// Azel's orbit: a tilted ring with a planet that cuts a gap where it crosses.
struct OrbitMark: Equatable {
    /// The ring's semi-major axis, before its 35° tilt.
    let major: CGFloat
    let ring: CGFloat
    let planet: CGFloat
    /// The gap between the planet's edge and the ring on either side of it.
    let clearance: CGFloat

    private static let startPhase: Double = {
        let angle = 41.4 * Double.pi / 180
        return (0..<12).reduce(angle) { phase, _ in angle + 0.25 * sin(2 * phase) }
    }()

    /// The planet's eccentric angle after `elapsed` seconds of orbits lasting `period` seconds.
    /// The planet starts where the static logo draws it and quickens along the near side of the ring.
    static func angle(after elapsed: TimeInterval, period: TimeInterval) -> Double {
        let phase = startPhase + elapsed.truncatingRemainder(dividingBy: period) * 2 * .pi / period
        return phase - 0.25 * sin(2 * phase)
    }
}

extension OrbitMark {
    /// The mark as white mask layers filling `frame`, its planet at `angle`, or circling every `period`
    /// seconds in step with `epoch` when there is one. `host` is the layer they animate on.
    func layers(in frame: CGRect, angle: Double, period: TimeInterval?, epoch: Date, on host: CALayer) -> [CALayer] {
        let minor = major * 0.443
        // Centered, then tilted, as the SwiftUI drawing placed it.
        var placement = CGAffineTransform(translationX: frame.width / 2, y: frame.height / 2).rotated(by: -35 * .pi / 180)
        let ring = CAShapeLayer()
        ring.frame = frame
        ring.path = CGPath(ellipseIn: CGRect(x: -major, y: -minor, width: 2 * major, height: 2 * minor), transform: &placement)
        ring.fillColor = nil
        ring.strokeColor = .white
        ring.lineWidth = self.ring
        func disc(_ radius: CGFloat, at angle: Double) -> CGPath {
            let center = CGPoint(x: major * cos(angle), y: -minor * sin(angle))
            return CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius),
                          transform: &placement)
        }
        // The ring shows everywhere but the gap around the planet. The rectangle covers the whole stroke.
        let outside = CGRect(origin: .zero, size: frame.size).insetBy(dx: -major - self.ring, dy: -major - self.ring)
        func gap(_ angle: Double) -> CGPath {
            let path = CGMutablePath()
            path.addRect(outside)
            path.addPath(disc(planet + clearance, at: angle))
            return path
        }
        let mask = LayerMotion.shape(gap(angle), fillRule: .evenOdd)
        mask.frame = CGRect(origin: .zero, size: frame.size)
        ring.mask = mask
        let body = LayerMotion.shape(disc(planet, at: angle))
        body.frame = frame
        if let period {
            // Sixty steps a second, as often as SwiftUI drew the mark.
            let steps = max(24, Int((period * 60).rounded()))
            func orbit(_ path: @escaping (Double) -> CGPath) -> CAKeyframeAnimation {
                LayerMotion.repeating(LayerMotion.keyframes("path", count: steps) { path(Self.angle(after: $0 * period, period: period)) },
                                      period: period, on: host, epoch: epoch)
            }
            mask.add(orbit(gap), forKey: "orbit")
            body.add(orbit { disc(planet, at: $0) }, forKey: "orbit")
        }
        return [ring, body]
    }
}
