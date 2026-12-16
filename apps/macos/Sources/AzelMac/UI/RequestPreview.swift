import AppKit
import Markdown
import SwiftUI

/// Keep the width of the whole preview. A paragraph hidden below the
/// fold can set the bubble width even when the first paragraph wraps.
/// Beyond the visible lines, only measure the text. We do not need to
/// instantiate an editor and selection handlers for each hidden item.
struct RequestPreview {
    private var remaining: Int

    static func throughLine(_ document: Markdown.Document, font: NSFont) -> Int? {
        // Count explicit lines only. Allow two extra for rounding and
        // inline code, which uses a slightly smaller font.
        let pitch = TranscriptBlocks.linePitch(font)
        let limit = Int(ceil(TranscriptMarkdown.requestHeight / max(1, pitch))) + 2
        var preview = Self(remaining: min(limit, TranscriptProse.previewRows))
        return preview.end(in: document)
    }

    private mutating func end(in node: any Markup) -> Int? {
        if node is Paragraph || node is Heading {
            guard node.children.contains(where: { $0 is Markdown.Text || $0 is InlineCode }) else { return nil }
            remaining -= 1
            if remaining > 0 {
                for child in node.children where child is LineBreak {
                    remaining -= 1
                    if remaining == 0 { break }
                }
            }
            return remaining <= 0 ? node.range?.upperBound.line : nil
        }
        guard node is Markdown.Document || node is ListItem || node is ListItemContainer || node is BlockQuote else {
            return nil
        }
        for child in node.children.prefix(TranscriptProse.previewRows) {
            if let last = end(in: child) { return last }
        }
        return nil
    }
}

struct HiddenRequestParagraph: View {
    let text: TranscriptLinkedText
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.themePalette) private var palette
    @Environment(\.displayScale) private var scale

    var body: some View {
        let style = text.style(face: prefs.conversationTypeface, palette: palette)
        Measurement(scale: scale) {
            Color.clear.layoutValue(key: ContentKey.self, value: text.content(style))
        }
    }

    private enum ContentKey: LayoutValueKey {
        static let defaultValue = NSAttributedString()
    }

    private struct Measurement: Layout {
        let scale: CGFloat

        struct Cache {
            var text: NSAttributedString?
            var sizes: [CGFloat: CGSize] = [:]
        }

        func makeCache(subviews: Subviews) -> Cache { Cache() }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
            // Nested lists repeatedly propose the same widths. Keep the
            // same small per-paragraph cache as the visible text views.
            let width = DocumentTextView.columnWidth(proposal, scale: scale)
            let text = subviews[0][ContentKey.self]
            if cache.text !== text { cache = Cache(text: text) }
            if let size = cache.sizes[width] { return size }
            let size = DocumentTextView.textSize(text, width: width)
            if cache.sizes.count >= 4 { cache.sizes.removeAll(keepingCapacity: true) }
            cache.sizes[width] = size
            return size
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}
