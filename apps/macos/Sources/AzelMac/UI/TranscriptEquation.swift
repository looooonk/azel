import SwiftUI

struct TranscriptEquation: View {
    let equation: String
    let size: CGFloat

    var body: some View {
        if let glyph = FormulaGlyph.render(equation, size: size, mode: .display) {
            let formula = EquationImage(image: glyph.image).fixedSize()
            ViewThatFits(in: .horizontal) {
                formula
                ScrollView(.horizontal) { formula }
            }.frame(maxWidth: .infinity)
        } else {
            Text(verbatim: equation).textSelection(.enabled).frame(maxWidth: .infinity)
        }
    }

    /// Draw the typeset formula at its natural size, independently of the
    /// flipped text drawing context left by a neighboring selectable paragraph.
    private struct EquationImage: NSViewRepresentable {
        let image: NSImage

        func makeNSView(context: Context) -> NSImageView {
            let view = NSImageView()
            view.imageScaling = .scaleNone
            return view
        }

        func updateNSView(_ view: NSImageView, context: Context) {
            view.image = image
            view.contentTintColor = context.environment.themePalette.ink.nsColor
            view.setAccessibilityLabel(image.accessibilityDescription)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
            CGSize(width: ceil(image.size.width), height: ceil(image.size.height))
        }
    }
}
