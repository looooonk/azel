import SwiftUI

/// The same projected ellipse, period and angular easing as the CLI's orbit mark.
struct OrbitLogo: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.scenePhase) private var scene
    @State private var start = Date()
    @State private var pointer: CGPoint?
    private static let startPhase: Double = {
        let angle = 41.4 * Double.pi / 180
        return (0..<12).reduce(angle) { phase, _ in angle + 0.25 * sin(2 * phase) }
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: motion == nil || scene != .active)) { frame in
            let elapsed = motion == nil ? 0 : frame.date.timeIntervalSince(start)
            Canvas { context, size in
                let major: CGFloat = 32
                let minor = major * 0.443
                let radius: CGFloat = 5.4
                let phase = Self.startPhase + elapsed.truncatingRemainder(dividingBy: 4.4) * 2 * .pi / 4.4
                let angle = phase - 0.25 * sin(2 * phase)
                let planet = CGPoint(x: major * cos(angle), y: -minor * sin(angle))
                context.clipToLayer { mark in
                    mark.translateBy(x: size.width / 2, y: size.height / 2)
                    mark.rotate(by: .degrees(-35))
                    mark.stroke(Path(ellipseIn: CGRect(x: -major, y: -minor, width: 2 * major, height: 2 * minor)),
                                with: .color(.white), lineWidth: 2.8)
                    let gap = radius + 2.4
                    mark.blendMode = .destinationOut
                    mark.fill(Path(ellipseIn: CGRect(x: planet.x - gap, y: planet.y - gap,
                                                     width: 2 * gap, height: 2 * gap)), with: .color(.white))
                    mark.blendMode = .normal
                    mark.fill(Path(ellipseIn: CGRect(x: planet.x - radius, y: planet.y - radius,
                                                     width: 2 * radius, height: 2 * radius)), with: .color(.white))
                }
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
