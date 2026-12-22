import Foundation

/// An open equation can wrap onto many lines as plain text, then collapse
/// to a single glyph. Publish it in one update when its delimiter arrives.
enum StreamingMath {
    // Consume escaped slashes and dollars before testing delimiters, so
    // a row break like \\[4pt] cannot start a second display.
    private static let tokens = #/\\\\|\\\$|\\[()\[\]]|\$\$?|\R[ \t]*\R|\\(?:begin|end)\{(?:aligned|equation\*?|[pbBvV]?matrix|cases|gather|split)\}|\\\z/#

    static func visible(_ text: String) -> String {
        guard text.containsBytes("\\") || text.containsBytes("$") else { return text }
        // Limit both the scan and the amount a stray opener can defer.
        // A fresh paragraph always releases an unmatched expression.
        let tail = text.utf8.suffix(4096)
        guard let start = tail.firstIndex(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "$") }) else { return text }
        // Fast path for LF paragraphs. The matcher handles CRLF and
        // whitespace-only lines as well.
        let suffix = text[start...]
        let paragraph = suffix.range(of: "\n\n", options: .backwards)?.upperBound ?? start
        let last = text[paragraph...]
        var pending: (start: String.Index, close: String)?
        for token in last.matches(of: tokens) {
            if token.0.first?.isNewline == true {
                pending = nil
                continue
            }
            if let current = pending {
                if token.0 == current.close { pending = nil }
                continue
            }
            let close: String
            switch token.0 {
            case #"\("#: close = #"\)"#
            case #"\["#: close = #"\]"#
            case "$$": close = "$$"
            case "$":
                // Keep ordinary currency and shell variables visible.
                let body = last[token.range.upperBound...]
                guard body.prefixMatch(of: #/(?:\\|[A-Za-z][_^])/#) != nil else { continue }
                close = "$"
            case "\\": close = ""
            case let opener where opener.hasPrefix("\\begin"):
                close = "\\end" + opener.dropFirst(6)
            default: continue
            }
            pending = (token.range.lowerBound, close)
        }
        guard let pending else { return text }
        let rest = text[pending.start...]
        if pending.close == "$", rest.contains(where: \.isNewline) { return text }
        guard !rest.contains("`"), !inCode(text, at: pending.start) else { return text }
        var prefix = text[..<pending.start]
        while prefix.last?.isNewline == true { prefix.removeLast() }
        return String(prefix)
    }

    private static func inCode(_ text: String, at index: String.Index) -> Bool {
        guard text.containsBytes("`") || text.containsBytes("~~~") else { return false }
        if text.containsBytes("```") || text.containsBytes("~~~") {
            var fence = TranscriptFence()
            for line in text[..<index].split(whereSeparator: \.isNewline) {
                fence.read(line.trimmingCharacters(in: .whitespaces))
            }
            if fence.open { return true }
        }
        let line = text[..<index].reversed().prefix { !$0.isNewline }
        return !line.filter { $0 == "`" }.count.isMultiple(of: 2)
    }
}
