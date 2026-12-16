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
            SelectableCodeText(content: NSAttributedString(string: equation), size: size).frame(maxWidth: .infinity)
        }
    }

    /// Draw the typeset formula at its natural size, independently of the
    /// flipped text drawing context left by a neighboring selectable paragraph.
    private struct EquationImage: NSViewRepresentable {
        let image: NSImage

        @Environment(\.documentSelection) private var selection
        @Environment(\.selectionPath) private var path

        final class GlyphView: NSImageView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        func makeNSView(context: Context) -> DocumentTextView {
            let text = DocumentTextView.readOnly()
            let glyph = GlyphView(frame: text.bounds)
            glyph.autoresizingMask = [.width, .height]
            glyph.imageScaling = .scaleNone
            text.addSubview(glyph)
            return text
        }

        func updateNSView(_ text: DocumentTextView, context: Context) {
            guard let glyph = text.subviews.compactMap({ $0 as? GlyphView }).first else { return }
            if glyph.image !== image {
                glyph.image = image
                glyph.setAccessibilityLabel(image.accessibilityDescription)
                // The image view draws the glyph upright. The attachment gives TextKit
                // the same selectable bounds and copies the equation as LaTeX.
                let attachment = NSTextAttachment()
                attachment.image = NSImage(size: image.size)
                attachment.bounds = CGRect(origin: .zero, size: image.size)
                let run = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
                run.addAttribute(.selectionReplacement, value: image.accessibilityDescription ?? "",
                                 range: NSRange(location: 0, length: run.length))
                text.textStorage?.setAttributedString(run)
            }
            glyph.contentTintColor = context.environment.themePalette.ink.nsColor
            text.bind(selection, path: path)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: DocumentTextView, context: Context) -> CGSize? {
            CGSize(width: ceil(image.size.width), height: ceil(image.size.height))
        }
    }
}
