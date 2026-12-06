import AppKit
import SwiftMath
import SwiftUI

/// Measure display math at its natural width. SwiftMath otherwise reuses the
/// rounded platform frame as a line-breaking constraint when the inspector opens.
struct TranscriptEquation: View {
    let equation: String
    let size: CGFloat

    var body: some View {
        ViewThatFits(in: .horizontal) {
            formula.fixedSize()
            ScrollView(.horizontal) { formula.fixedSize() }
        }.frame(maxWidth: .infinity)
    }

    private var formula: some View { LabelView(equation: equation, size: size) }

    private struct LabelView: NSViewRepresentable {
        let equation: String
        let size: CGFloat
        func makeNSView(context: Context) -> MTMathUILabel {
            let label = MTMathUILabel()
            label.labelMode = .display
            label.textAlignment = .center
            label.preferredMaxLayoutWidth = 1_000_000
            return label
        }
        func updateNSView(_ label: MTMathUILabel, context: Context) {
            if label.latex != equation { label.latex = equation }
            if label.fontSize != size { label.fontSize = size }
            label.textColor = context.environment.themePalette.ink.nsColor
            label.setAccessibilityLabel(equation)
        }
        func sizeThatFits(_ proposal: ProposedViewSize, nsView label: MTMathUILabel, context: Context) -> CGSize? {
            let measured = label.fittingSize
            return CGSize(width: ceil(max(1, measured.width)) + 1, height: ceil(max(1, measured.height)) + 1)
        }
    }
}
