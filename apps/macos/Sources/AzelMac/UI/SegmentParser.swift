import Foundation
import Markdown

/// MarkdownReader indexes source ranges for every block from the beginning
/// of the document. When there is no math, reuse the same CommonMark tree
/// directly and ask the reader only for the rendering environment.
final class SegmentParser {
    // Limit how many native paragraphs are installed in one scroll step.
    // This only affects display. Indexing links and styling drafts can use
    // larger runs without causing a burst of new text views.
    private static let displayRunBytes = 440

    private var cached: (source: String, document: Markdown.Document?)?

    /// Inline math needs the math reader. Its source-range indexing can
    /// take seconds on a long article with reference definitions at the end.
    /// Give each run a copy of a small reference footer, but only when the
    /// complete Markdown tree (including resolved links) is unchanged.
    static func segments(_ text: String) -> [Substring] {
        let original = TranscriptSegments.split(text, minimumLength: displayRunBytes)
        guard original.count == 1, text.utf8.count >= 12_000, text.containsBytes("]:"),
              (text.containsBytes("\\(") && text.containsBytes("\\)")) ||
                 mayHaveDollarPair(text, allowSpaceBeforeClose: false) else { return original }
        var text = text
        text.makeContiguousUTF8()
        var start = text.startIndex
        for line in MarkdownLines(text) where line.text.isEmpty {
            start = line.ending.endIndex
        }
        let footer = text[start...]
        guard footer.first == "[", footer.utf8.count <= 2_048,
              Document(parsing: String(footer)).childCount == 0 else { return original }
        let parts = TranscriptSegments.split(String(text[..<start]), minimumLength: displayRunBytes)
        guard parts.count > 1 else { return original }

        // A definition could be inside a literal code example or HTML.
        // Compare matching children in order and keep the original on any
        // ambiguity, including an extra block or a different destination.
        let whole = Document(parsing: text)
        var blocks = whole.children.makeIterator()
        var result: [Substring] = []
        for part in parts {
            let source = footer + "\n\n" + part
            for node in Document(parsing: String(source)).children {
                guard let next = blocks.next(), node.hasSameStructure(as: next) else { return original }
            }
            result.append(source)
        }
        return blocks.next() == nil ? result : original
    }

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

    private static func mayHaveDollarPair(_ text: String, allowSpaceBeforeClose: Bool = true) -> Bool {
        guard text.containsBytes("$") else { return false }
        // Inline dollar math stays on one line. A display delimiter ($$)
        // already has two dollar signs on its opening line.
        var opened = false
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == 10 || byte == 13 { opened = false }
            if byte == UInt8(ascii: "$") {
                // Skip the extra footer pass for shell commands like "$HOME $PATH".
                // The reader itself still gets every possible pair.
                if opened, allowSpaceBeforeClose || (previous != 32 && previous != 9) { return true }
                opened = true
            }
            previous = byte
        }
        return false
    }

    private static func hasDollarInText(_ node: any Markup) -> Bool {
        if let text = node as? Markdown.Text { return text.string.containsBytes("$") }
        return node.children.contains(where: hasDollarInText)
    }
}
