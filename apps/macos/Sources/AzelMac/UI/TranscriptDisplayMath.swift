import Foundation
import Markdown
import MarkdownView

/// CommonMark can put surrounding sentences and a display equation in one paragraph.
/// Split only at math tokens emitted by the parser; retain links and emphasis on both sides.
enum TranscriptDisplayMath {
    enum Part {
        case prose(Paragraph)
        case equation(String)
    }

    private enum Fragment {
        case inline(any InlineMarkup)
        case equation(String)
    }

    private static let placeholder = #/markdownview-math\(display:([0-9a-fA-F-]{36})\)/#

    static func parts(of paragraph: any InlineContainer, math: MarkdownMathContext?) -> [Part]? {
        guard let storage = math?.displayMathStorage, !storage.isEmpty,
              paragraph.plainText.contains("markdownview-math(display:") else { return nil }
        var result: [Part] = []
        var pending: [any InlineMarkup] = []
        func flush() {
            if let first = pending.firstIndex(where: { !isBreak($0) }),
               let last = pending.lastIndex(where: { !isBreak($0) }) {
                result.append(.prose(Paragraph(pending[first...last])))
            }
            pending.removeAll(keepingCapacity: true)
        }
        for child in paragraph.inlineChildren {
            for piece in fragments(child, storage: storage) {
                switch piece {
                case .inline(let inline): pending.append(inline)
                case .equation(let latex): flush(); result.append(.equation(latex))
                }
            }
        }
        guard !result.isEmpty else { return nil }
        flush()
        return result
    }

    private static func isBreak(_ node: any InlineMarkup) -> Bool {
        node is SoftBreak || node is LineBreak
    }

    private static func fragments(_ node: any InlineMarkup, storage: [UUID: String]) -> [Fragment] {
        if let text = node as? Markdown.Text {
            var result: [Fragment] = []
            var start = text.string.startIndex
            for match in text.string.matches(of: placeholder) {
                guard let id = UUID(uuidString: String(match.1)), let latex = storage[id] else { continue }
                if start < match.range.lowerBound {
                    result.append(.inline(Markdown.Text(String(text.string[start..<match.range.lowerBound]))))
                }
                // The reader also emits standalone environments, whose
                // begin/end commands are part of the equation itself.
                let wrapped = latex.hasPrefix("$$") || latex.hasPrefix("\\[")
                let body = wrapped ? latex.dropFirst(2).dropLast(2) : latex[...]
                result.append(.equation(body.trimmingCharacters(in: .whitespacesAndNewlines)))
                start = match.range.upperBound
            }
            guard !result.isEmpty else { return [.inline(node)] }
            if start < text.string.endIndex { result.append(.inline(Markdown.Text(String(text.string[start...])))) }
            return result
        }
        guard let container = node as? any InlineContainer, !(node is Markdown.Image) else { return [.inline(node)] }
        var pieces: [Fragment] = []
        var children: [any Markup] = []
        func flush() {
            if !children.isEmpty, let wrapped = node.withUncheckedChildren(children) as? any InlineMarkup {
                pieces.append(.inline(wrapped))
            }
            children.removeAll(keepingCapacity: true)
        }
        for child in container.inlineChildren {
            for piece in fragments(child, storage: storage) {
                switch piece {
                case .inline(let inline): children.append(inline)
                case .equation: flush(); pieces.append(piece)
                }
            }
        }
        guard !pieces.isEmpty else { return [.inline(node)] }
        flush()
        return pieces
    }
}
