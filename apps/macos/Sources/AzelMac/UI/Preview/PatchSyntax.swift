import AppKit

/// PatchBlock draws in TextKit. Keep the highlighter's UTF-16 coordinates
/// and colors, without converting every source line to Swift AttributedString.
struct PatchSyntax {
    struct Run: Equatable {
        var range: NSRange
        let color: NSColor
    }

    private var lines: [String: (text: String, runs: [Run])] = [:]

    init() {}

    init(patch: String, ext: String, dark: Bool) {
        var seen = Set<String>()
        let strings = patch.gitLines.compactMap { line -> String? in
            guard let prefix = line.first, " +-".contains(prefix) else { return nil }
            let source = String(line.dropFirst())
            return seen.insert(source).inserted ? source : nil
        }
        let source = strings.joined(separator: "\n")
        guard let colors = PreviewHighlighter.shared.highlight(source, ext: ext, dark: dark) else { return }
        var start = 0
        for text in strings {
            let line = NSRange(location: start, length: text.utf16.count)
            var runs: [Run] = []
            colors.enumerateAttribute(.foregroundColor, in: line, options: .longestEffectiveRangeNotRequired) { value, range, _ in
                guard let color = value as? NSColor else { return }
                var local = NSIntersectionRange(line, range)
                local.location -= start
                runs.append(Run(range: local, color: color))
            }
            if !runs.isEmpty { lines[text] = (text, runs) }
            start = NSMaxRange(line) + 1
        }
    }

    subscript(_ text: String) -> [Run] {
        // Canonically equivalent dictionary keys can have different
        // UTF-16 offsets. Apply runs only to the exact source.
        guard let entry = lines[text], entry.text.utf8.elementsEqual(text.utf8) else { return [] }
        return entry.runs
    }

    /// Highlight the middle that changed, keeping whole grapheme clusters
    /// on both sides. A pure insertion has no highlight on the old side.
    static func changedRange(in text: String, comparedTo other: String) -> NSRange? {
        var start = text.startIndex, end = text.endIndex
        var left = other.startIndex, right = other.endIndex
        while start < end, left < right, text[start] == other[left] {
            text.formIndex(after: &start)
            other.formIndex(after: &left)
        }
        while start < end, left < right {
            let a = text.index(before: end), b = other.index(before: right)
            guard text[a] == other[b] else { break }
            end = a
            right = b
        }
        return start < end ? NSRange(start..<end, in: text) : nil
    }
}
