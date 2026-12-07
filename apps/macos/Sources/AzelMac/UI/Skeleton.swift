import AppKit
import SwiftUI

/// Placeholder geometry for content that is still loading.
///
/// `shapes` only describes where the content will be: it is laid out but not drawn, and its
/// `SkeletonBar`s mask one muted fill with a soft highlight sweeping across all of them together.
/// The highlight stops when motion is reduced.
struct Skeleton<Shapes: View>: View {
    private let shapes: Shapes

    init(@ViewBuilder shapes: () -> Shapes) {
        self.shapes = shapes()
    }

    var body: some View {
        shapes.hidden()
            .overlay { SkeletonPaint(shapes: shapes) }
            .allowsHitTesting(false)
    }
}

/// One placeholder shape inside a `Skeleton`.
///
/// Without a fixed `width` the bar takes the proposed width and covers `fraction` of it, so a
/// column of bars reads like lines of text. `trailing` anchors that share on the right. A nil
/// `height` takes the proposed height, for blocks such as images. Bars are capsules by default.
struct SkeletonBar: View {
    var width: CGFloat?
    var fraction: CGFloat = 1
    var height: CGFloat? = 8
    var radius: CGFloat?
    var trailing = false

    var body: some View {
        SkeletonShape(fraction: fraction, radius: radius ?? .infinity, trailing: trailing)
            .fill(.black)
            .frame(width: width, height: height)
    }
}

private struct SkeletonShape: Shape {
    let fraction: CGFloat
    let radius: CGFloat
    let trailing: Bool

    func path(in rect: CGRect) -> Path {
        let width = rect.width * min(max(fraction, 0), 1)
        let bar = CGRect(x: trailing ? rect.maxX - width : rect.minX, y: rect.minY, width: width, height: rect.height)
        return Path(roundedRect: bar, cornerRadius: min(radius, bar.height / 2, bar.width / 2), style: .continuous)
    }
}

private struct SkeletonPaint<Shapes: View>: View {
    let shapes: Shapes
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Derive both tones from the foreground so skeletons also read on dark overlays.
        Rectangle().fill(.foreground.opacity(0.075)).mask { shapes }
            .overlay { if motion != nil && !reduceMotion { SkeletonSweep(shapes: shapes) } }
            .accessibilityHidden(true)
    }
}

/// The highlight that sweeps across a skeleton's shapes, moved by Core Animation.
private struct SkeletonSweep<Shapes: View>: NSViewRepresentable {
    let shapes: Shapes

    func makeNSView(context: Context) -> SkeletonSweepView { SkeletonSweepView() }

    func updateNSView(_ view: SkeletonSweepView, context: Context) {
        view.fill(Rectangle().fill(.foreground.opacity(0.055)).mask { shapes }, in: context.environment)
    }
}

private final class SkeletonSweepView: LayerMotionView {
    private static let period: TimeInterval = 1.6

    override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
        let width = min(max(110, bounds.width * 0.45), 340)
        let band = LayerMotion.band(width: width, height: bounds.height)
        band.position = CGPoint(x: -width / 2, y: bounds.midY)
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width / 2
        sweep.toValue = bounds.width + width / 2
        band.add(LayerMotion.repeating(sweep, period: Self.period, on: host), forKey: "sweep")
        let mask = CALayer()
        mask.addSublayer(band)
        return Motion(outer: mask)
    }
}

/// Lines of source code with a line-number gutter, for file and diff contents that are still loading.
struct CodeSkeleton: View {
    /// Indent levels and the share of the remaining width each line covers. Zero is a blank line.
    private static let pattern: [(indent: Int, fraction: CGFloat)] = [
        (0, 0.38), (0, 0.55), (1, 0.62), (2, 0.48), (2, 0.7), (1, 0.22), (0, 0), (0, 0.5),
        (1, 0.66), (1, 0.4), (2, 0.58), (1, 0.18), (0, 0.12), (0, 0), (0, 0.44), (1, 0.6),
    ]

    var lines = 10
    var rowHeight: CGFloat = 18

    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<max(1, lines), id: \.self) { index in
                    let line = Self.pattern[index % Self.pattern.count]
                    HStack(spacing: 14) {
                        SkeletonBar(width: index + 1 < 10 ? 7 : 13, height: 7).frame(width: 30, alignment: .trailing)
                        SkeletonBar(fraction: line.fraction, height: 7).padding(.leading, CGFloat(line.indent) * 16)
                    }.frame(height: rowHeight)
                }
            }.padding(.vertical, 7).padding(.trailing, 12)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading")
    }
}

/// Paragraph lines for rendered prose that is still loading. A zero fraction leaves a paragraph break.
struct ProseSkeleton: View {
    private static let fractions: [CGFloat] = [0.96, 0.91, 0.98, 0.62, 0, 0.94, 0.88, 0.4]
    var lines = 8

    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<max(1, lines), id: \.self) { index in
                    SkeletonBar(fraction: Self.fractions[index % Self.fractions.count], height: 9)
                }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading")
    }
}

/// Result rows while a search runs: an icon and a title, with a trailing detail or a context line below.
struct SearchSkeleton: View {
    private static let fractions: [CGFloat] = [0.62, 0.44, 0.71, 0.53, 0.38, 0.66]
    let rows: Int
    var detail = false
    var context = false

    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(0..<max(1, rows), id: \.self) { index in
                    let fraction = Self.fractions[index % Self.fractions.count]
                    if context {
                        VStack(alignment: .leading, spacing: 7) {
                            SkeletonBar(fraction: fraction * 0.6, height: 8)
                            SkeletonBar(fraction: min(1, fraction + 0.25), height: 6)
                        }.padding(5).frame(height: 38)
                    } else {
                        HStack(spacing: 8) {
                            SkeletonBar(width: 14, height: 14, radius: 4).frame(width: 16)
                            SkeletonBar(fraction: fraction, height: 8)
                            if detail { SkeletonBar(width: 64, height: 6) }
                        }.padding(.horizontal, 9).frame(height: 30)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Searching")
    }
}
