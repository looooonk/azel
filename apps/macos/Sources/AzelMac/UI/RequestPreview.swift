import AppKit
import Markdown

/// The 220-point preview only needs the beginning of a long request.
/// Capping each list separately can still create hundreds of hidden text
/// views. Count visible paragraphs across nested lists and quotes, after
/// parsing the whole request so later link definitions still resolve.
struct RequestPreview {
    private let font: NSFont
    private var fillsBubble = false
    private var remaining: Int

    static func trim(_ document: Document, font: NSFont) -> any Markup {
        // Each counted paragraph occupies at least one line. Allow just
        // one em per line and keep an extra line beyond the clipped edge.
        let limit = Int(TranscriptMarkdown.requestHeight / max(1, font.pointSize)) + 2
        var preview = Self(font: font, remaining: min(limit, TranscriptProse.previewRows))
        let clipped = preview.prefix(document)
        // A wider line below the fold can still determine the bubble's
        // width. Keep the original layout unless the prefix fills it.
        return preview.fillsBubble ? clipped : document
    }

    private mutating func prefix(_ node: any Markup) -> any Markup {
        if node is Paragraph || node is Heading {
            // Images and invisible tags may have no height on first layout.
            if node.children.contains(where: { $0 is Markdown.Text || $0 is InlineCode }) {
                remaining -= 1
            }
            if !fillsBubble, node is Paragraph {
                for child in node.children {
                    if child is LineBreak { break }
                    guard let text = child as? Markdown.Text, text.string.utf8.count >= 64 else { continue }
                    let sample = String(text.string.prefix(200))
                    if !sample.contains("markdownview-math("),
                       (sample as NSString).size(withAttributes: [.font: font]).width >= TranscriptMarkdown.requestWidth {
                        fillsBubble = true
                        break
                    }
                }
            }
            return node
        }
        guard node is Document || node is ListItem || node is ListItemContainer || node is BlockQuote else {
            return node
        }
        var children: [any Markup] = []
        for child in node.children.prefix(TranscriptProse.previewRows) {
            guard remaining > 0 else { break }
            children.append(prefix(child))
        }
        if remaining > 0 && children.count == node.childCount { return node }
        // Each retained node has the same type as the original child.
        return node.withUncheckedChildren(children)
    }
}
