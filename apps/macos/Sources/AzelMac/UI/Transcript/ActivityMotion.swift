import AppKit
import SwiftUI

/// The filmed active label has a short sweep followed by a longer dim interval.
struct ActiveTranscriptLabel: View {
    let title: String
    var rate: Int?
    var elapsed: String?

    var body: some View {
        ActivityShimmer(active: true) {
            HStack(spacing: 6) {
                ActivityOrbit()
                Text(title)
                if let rate {
                    Text("·").accessibilityHidden(true)
                    Text("\(rate) tok/s").monospacedDigit()
                }
                if let elapsed {
                    Text("·").accessibilityHidden(true)
                    Text(elapsed).monospacedDigit()
                }
            }
        }
        .font(DesktopFont.callout).foregroundStyle(.secondary)
    }
}

/// Titles share a slower sweep with each other. Working labels and their
/// orbit marks stay on their own clock.
enum ActivityGlint {
    case working, sessionTitle

    var period: TimeInterval { self == .sessionTitle ? 3.6 : 2.5 }
    private var sweep: TimeInterval { self == .sessionTitle ? 1.85 : 0.78 }

    var color: Color {
        switch self {
        case .working: Color.primary.opacity(0.75)
        // Fade toward the canvas inside the glyphs, including on light themes.
        case .sessionTitle: PanelColor.canvas.opacity(0.46)
        }
    }

    /// A view inside the label passes the label's frame to show its own part of the sweep.
    func band(across label: CGRect, height: CGFloat, on host: CALayer) -> CAGradientLayer {
        let width = max(18, label.width * (self == .sessionTitle ? 0.58 : 0.34))
        let band = LayerMotion.band(width: width, height: height)
        let rest = label.maxX + width / 2
        band.position = CGPoint(x: rest, y: height / 2)
        let pass = CAKeyframeAnimation(keyPath: "position.x")
        pass.values = [label.minX - width / 2, rest, rest]
        pass.keyTimes = [0, NSNumber(value: sweep / period), 1]
        band.add(LayerMotion.repeating(pass, period: period, on: host), forKey: "sweep")
        return band
    }
}

/// Azel's orbit mark at the label's size. Its planet circles once per sweep of the label's glint.
struct ActivityOrbit: View {
    // Bolder than the large logo, so the ring, planet and gap stay legible at text size.
    static let mark = OrbitMark(major: 6.4, ring: 1.3, planet: 1.9, clearance: 1)
    // WorkspaceView resolves both the system and app Reduce Motion settings.
    @Environment(\.desktopMotion) private var motion
    @Environment(\.activityGlintMask) private var glintMask
    @Environment(\.activityGlintLabel) private var glintLabel

    var body: some View {
        Group {
            // The mark shows its own part of the glint, so the label's glint passes over empty space here.
            if glintMask { Color.clear } else {
                OrbitLayers(mark: Self.mark, period: ActivityGlint.working.period, moving: motion != nil,
                            glint: glintLabel)
            }
        }
        .frame(width: 15, height: 15)
        .anchorPreference(key: ActivityOrbitBounds.self, value: .bounds) { $0 }
        .accessibilityHidden(true)
    }
}

/// Where a label's orbit mark is, for the mark to find the label's glint.
private struct ActivityOrbitBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct ActivityGlintMaskKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ActivityGlintLabelKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

private extension EnvironmentValues {
    /// Whether the view draws into the glint's mask rather than on screen.
    var activityGlintMask: Bool {
        get { self[ActivityGlintMaskKey.self] }
        set { self[ActivityGlintMaskKey.self] = newValue }
    }

    /// While a label's glint runs, the label's frame in the coordinates of its orbit mark.
    var activityGlintLabel: CGRect? {
        get { self[ActivityGlintLabelKey.self] }
        set { self[ActivityGlintLabelKey.self] = newValue }
    }
}

/// A glint that sweeps across `label` while it is active.
struct ActivityShimmer<Label: View>: View {
    @Environment(\.desktopMotion) private var motion
    let active: Bool
    @ViewBuilder let label: Label
    /// The label's frame in the coordinates of its orbit mark, which shows its own part of the glint.
    @State private var markLabel: CGRect?

    var body: some View {
        let glinting = active && motion != nil
        label.environment(\.activityGlintLabel, glinting ? markLabel : nil)
            .overlayPreferenceValue(ActivityOrbitBounds.self) { orbit in
                if glinting {
                    GeometryReader { geometry in
                        let frame = orbit.map { anchor in
                            let mark = geometry[anchor]
                            // Only the horizontal offset affects the sweep.
                            // Vertical pixel alignment varies as the chat scrolls
                            // and would keep rebuilding the entire orbit.
                            return CGRect(origin: CGPoint(x: -mark.minX, y: 0), size: geometry.size)
                        }
                        GlintLayers(label: label).onChange(of: frame, initial: true) { markLabel = $1 }
                    }
                    .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }
}

/// The glint, moved by Core Animation. It shows through the label's own shape and opacity.
struct GlintLayers<Label: View>: NSViewRepresentable {
    let label: Label
    var glint: ActivityGlint = .working

    func makeNSView(context: Context) -> GlintView { GlintView() }

    func updateNSView(_ view: GlintView, context: Context) {
        view.glint = glint
        view.fill(Rectangle().fill(glint.color).mask { label.environment(\.activityGlintMask, true) },
                  in: context.environment)
    }

    final class GlintView: LayerMotionView {
        var glint: ActivityGlint = .working {
            didSet { if glint != oldValue { needsLayout = true } }
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            let outer = CALayer()
            outer.addSublayer(glint.band(across: bounds, height: bounds.height, on: host))
            return Motion(outer: outer)
        }
    }
}

/// An orbit mark in the foreground style, its planet moved by Core Animation.
struct OrbitLayers: NSViewRepresentable {
    let mark: OrbitMark
    /// Seconds per orbit.
    let period: TimeInterval
    /// Whether the planet moves. A still one stays where the still logo draws it.
    let moving: Bool
    /// The frame, in the mark's coordinates, of a label whose glint passes over the mark.
    ///
    /// The mark lights its part of the glint inside its own shape. A copy of the mark in the label's glint
    /// view snapped to the pixel grid apart from this one, and on 1x displays lit thin lines around it.
    var glint: CGRect?
    var epoch = LayerMotion.clockEpoch

    func makeNSView(context: Context) -> OrbitView { OrbitView() }

    func updateNSView(_ view: OrbitView, context: Context) {
        view.fill(Rectangle().fill(.foreground), in: context.environment)
        view.show(OrbitView.Shown(mark: mark, period: period, moving: moving, epoch: epoch, glint: glint,
                                  glintColor: ActivityGlint.working.color.resolve(in: context.environment).cgColor))
    }

    final class OrbitView: LayerMotionView {
        struct Shown: Equatable {
            let mark: OrbitMark
            let period: TimeInterval
            let moving: Bool
            let epoch: Date
            let glint: CGRect?
            let glintColor: CGColor
        }

        private var shown: Shown?

        func show(_ shown: Shown) {
            guard shown != self.shown else { return }
            self.shown = shown
            needsLayout = true
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            guard let shown else { return Motion() }
            let mask = CALayer()
            for part in shown.mark.layers(in: bounds, angle: OrbitMark.angle(after: 0, period: shown.period),
                                          period: shown.moving ? shown.period : nil, epoch: shown.epoch, on: host) {
                mask.addSublayer(part)
            }
            guard let label = shown.glint else { return Motion(outer: mask) }
            let glint = CALayer()
            glint.backgroundColor = shown.glintColor
            glint.mask = ActivityGlint.working.band(across: label, height: bounds.height, on: host)
            return Motion(outer: mask, overlay: glint)
        }
    }
}
