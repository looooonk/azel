import AppKit
import SwiftUI

/// Animate the colors on the render server, keeping the effort label and
/// slider out of the SwiftUI update loop for the lifetime of the popover.
struct EffortColor: ViewModifier {
    let effort: String
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if ["ultra", "ultracode", "persistent"].contains(effort) {
            if reduceMotion || prefs.reduceMotion {
                content.foregroundStyle(LinearGradient(colors: Self.colors(phase: 0), startPoint: .leading, endPoint: .trailing))
            } else {
                content.foregroundStyle(.clear)
                    .overlay {
                        EffortGradient()
                            .mask(content.foregroundStyle(.white))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            }
        } else {
            content.foregroundStyle(prefs.accent)
        }
    }

    static func colors(phase: Double) -> [Color] {
        (0...8).map { stop in
            let hue = Double(stop) / 8 - phase
            return Color(hue: hue - floor(hue), saturation: 0.66, brightness: 0.96)
        }
    }
}

private struct EffortGradient: NSViewRepresentable {
    func makeNSView(context: Context) -> GradientView { GradientView(frame: .zero) }

    func updateNSView(_ view: GradientView, context: Context) {
        view.reversed = context.environment.layoutDirection == .rightToLeft
    }

    final class GradientView: NSView {
        private let gradient = CAGradientLayer()
        var reversed = false {
            didSet {
                guard reversed != oldValue else { return }
                gradient.startPoint = CGPoint(x: reversed ? 1 : 0, y: 0.5)
                gradient.endPoint = CGPoint(x: reversed ? 0 : 1, y: 0.5)
            }
        }

        // The eight intervals of the gradient and six sectors of the hue
        // wheel share these boundaries. RGB changes linearly between them.
        private static let colors = (0...24).map { index in
            EffortColor.colors(phase: Double(index) / 24).map { NSColor($0).cgColor }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.colors = Self.colors.first
            layer?.addSublayer(gradient)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.frame = bounds
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else {
                gradient.removeAllAnimations()
                return
            }
            let animation = CAKeyframeAnimation(keyPath: "colors")
            animation.values = Self.colors
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            gradient.add(LayerMotion.repeating(animation, period: 4, on: gradient), forKey: "effort")
        }
    }
}
