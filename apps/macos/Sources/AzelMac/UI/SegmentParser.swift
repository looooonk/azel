import Foundation
import Markdown

/// MarkdownReader indexes source ranges for every block from the beginning
/// of the document. When there is no math, reuse the same CommonMark tree
/// directly and ask the reader only for the rendering environment.
final class SegmentParser {
    private var cached: (source: String, document: Markdown.Document?)?

    func plainDocument(_ source: String) -> Markdown.Document? {
        if let cached, cached.source == source { return cached.document }
        let document = Self.parseIfPlain(source)
        cached = (source, document)
        return document
    }

    private static func parseIfPlain(_ text: String) -> Markdown.Document? {
        // A Swift interpolation or an unfinished equation often has only
        // an opener. Let the reader decide whenever a pair is possible.
        if text.containsBytes("\\(") && text.containsBytes("\\)") ||
            text.containsBytes("\\[") && text.containsBytes("\\]") ||
            text.containsBytes("\\begin{") && text.containsBytes("\\end{") { return nil }

        guard mayHaveDollarPair(text) else { return Markdown.Document(parsing: text) }
        // Shell examples can have hundreds of dollar signs. For a long
        // segment, check the parsed prose before invoking the math reader.
        guard text.utf8.count > TranscriptSegments.minimumLength,
              text.containsBytes("`") || text.containsBytes("~~~") else { return nil }
        let document = Markdown.Document(parsing: text)
        return hasDollarInText(document) ? nil : document
    }

    private static func mayHaveDollarPair(_ text: String) -> Bool {
        guard text.containsBytes("$") else { return false }
        // Inline dollar math stays on one line. A display delimiter ($$)
        // already has two dollar signs on its opening line.
        var opened = false
        for byte in text.utf8 {
            if byte == 10 || byte == 13 { opened = false }
            if byte == UInt8(ascii: "$") {
                if opened { return true }
                opened = true
            }
        }
        return false
    }

    private static func hasDollarInText(_ node: any Markup) -> Bool {
        if let text = node as? Markdown.Text { return text.string.containsBytes("$") }
        return node.children.contains(where: hasDollarInText)
    }
}
