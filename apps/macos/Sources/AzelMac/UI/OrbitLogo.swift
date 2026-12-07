import SwiftUI

/// The same projected ellipse, period and angular easing as the CLI's orbit mark.
struct OrbitLogo: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.scenePhase) private var scene
    @State private var start = Date()
    @State private var pointer: CGPoint?
    private static let mark = OrbitMark(major: 32, ring: 2.8, planet: 5.4, clearance: 2.4)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: motion == nil || scene != .active)) { frame in
            let elapsed = motion == nil ? 0 : frame.date.timeIntervalSince(start)
            Canvas { context, size in
                Self.mark.clip(&context, in: size, angle: OrbitMark.angle(after: elapsed, period: 4.4))
                let bounds = Path(CGRect(origin: .zero, size: size))
                context.fill(bounds, with: .color(.primary.opacity(0.76)))
                if motion != nil {
                    // One diagonal pass followed by a quiet interval, like the CLI glint.
                    let sweep = elapsed.truncatingRemainder(dividingBy: 2) * 75 - 18
                    context.fill(bounds, with: .linearGradient(Gradient(colors: [.clear, .primary, .clear]),
                        startPoint: CGPoint(x: sweep - 10, y: sweep - 10),
                        endPoint: CGPoint(x: sweep + 10, y: sweep + 10)))
                    if let pointer {
                        context.fill(bounds, with: .radialGradient(Gradient(colors: [.primary, .clear]),
                            center: pointer, startRadius: 0, endRadius: 14))
                    }
                }
            }
        }
        .frame(width: 66, height: 66)
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointer = location
            case .ended: pointer = nil
            }
        }.accessibilityHidden(true)
    }
}

/// Azel's orbit: a tilted ring with a planet that cuts a gap where it crosses.
struct OrbitMark {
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

    /// Restricts later drawing in `context` to the mark, centered in `size`.
    func clip(_ context: inout GraphicsContext, in size: CGSize, angle: Double) {
        let minor = major * 0.443
        let center = CGPoint(x: major * cos(angle), y: -minor * sin(angle))
        func disc(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
        }
        context.clipToLayer { mark in
            mark.translateBy(x: size.width / 2, y: size.height / 2)
            mark.rotate(by: .degrees(-35))
            mark.stroke(Path(ellipseIn: CGRect(x: -major, y: -minor, width: 2 * major, height: 2 * minor)),
                        with: .color(.white), lineWidth: ring)
            mark.blendMode = .destinationOut
            mark.fill(disc(planet + clearance), with: .color(.white))
            mark.blendMode = .normal
            mark.fill(disc(planet), with: .color(.white))
        }
    }
}
