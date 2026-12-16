import AppKit
import SwiftUI

struct SelectableCodeText: NSViewRepresentable {
    let content: NSAttributedString
    let size: CGFloat
    var rows: DocumentSelection.Rows?
    @Environment(\.documentSelection) private var selection
    @Environment(\.selectionPath) private var path

    func makeNSView(context: Context) -> DocumentTextView { DocumentTextView.readOnly() }

    func updateNSView(_ view: DocumentTextView, context: Context) {
        let styled = NSMutableAttributedString(attributedString: content)
        let range = NSRange(location: 0, length: styled.length)
        styled.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), range: range)
        let ink = context.environment.themePalette.ink.nsColor
        styled.enumerateAttribute(.foregroundColor, in: range) { color, span, _ in
            if color == nil { styled.addAttribute(.foregroundColor, value: ink, range: span) }
        }
        if view.textStorage?.isEqual(to: styled) != true { view.textStorage?.setAttributedString(styled) }
        view.rows = rows
        view.bind(selection, path: path)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DocumentTextView, context: Context) -> CGSize? {
        nsView.measured(proposal, scale: context.environment.displayScale, plainCode: rows == nil)
    }
}
