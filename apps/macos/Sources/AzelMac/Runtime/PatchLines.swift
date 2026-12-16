import Foundation

extension String {
    /// Git separates patch records with LF. Scan the bytes so a large diff
    /// doesn't have to decode every character. Strip CR only as part of
    /// CRLF, keeping both ends of each slice on character boundaries.
    var gitLines: [Substring] {
        let bytes = utf8
        var start = bytes.startIndex
        var lines: [Substring] = []
        for newline in bytes.indices where bytes[newline] == UInt8(ascii: "\n") {
            let windows = bytes[start..<newline].last == UInt8(ascii: "\r")
            let end = windows ? bytes.index(before: newline) : newline
            lines.append(self[start..<end])
            start = bytes.index(after: newline)
        }
        lines.append(self[start...])
        return lines
    }
}

/// Numbered source lines from a unified Git patch. Coordinates are one-based.
struct PatchLines {
    struct Line: Equatable {
        let number: Int
        let text: String
        var noNewline = false
    }
    struct Gap: Hashable {
        let old: Range<Int>
        let newStart: Int
    }
    enum Row: Equatable {
        case lines(old: Line?, new: Line?, changed: Bool)
        case gap(Gap)
        case note(old: Bool, new: Bool, text: String)
    }

    let rows: [Row]

    init(_ patch: String, split: Bool) {
        var rows: [Row] = [], removed: [Line] = [], added: [Line] = []
        var old = 1, new = 1, inHunk = false
        func pair(_ left: Line?, _ right: Line?, changed: Bool) {
            rows.append(.lines(old: left, new: right, changed: changed))
            if left?.noNewline == true || right?.noNewline == true {
                rows.append(.note(old: left?.noNewline == true, new: right?.noNewline == true, text: "No newline at end of file"))
            }
        }
        func flush() {
            if split {
                for i in 0..<max(removed.count, added.count) {
                    pair(removed.indices.contains(i) ? removed[i] : nil, added.indices.contains(i) ? added[i] : nil, changed: true)
                }
            } else {
                for line in removed { pair(line, nil, changed: true) }
                for line in added { pair(nil, line, changed: true) }
            }
            removed.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
        }
        func firstLine(_ spec: Substring) -> Int? {
            let coordinates = spec.dropFirst().split(separator: ",")
            guard let first = coordinates.first, let line = Int(first) else { return nil }
            // A zero-length range is anchored after the indicated line.
            return coordinates.count == 2 && coordinates[1] == "0" ? line + 1 : line
        }
        for raw in patch.gitLines {
            if raw.hasPrefix("@@ ") {
                flush()
                let parts = raw.split(separator: " ")
                guard parts.count >= 4, let before = firstLine(parts[1]), let after = firstLine(parts[2]) else { continue }
                let skipped = min(before - old, after - new)
                if skipped > 0 { rows.append(.gap(Gap(old: old..<(old + skipped), newStart: new))) }
                old = before; new = after; inHunk = true
            } else if inHunk, let prefix = raw.first {
                let text = String(raw.dropFirst())
                switch prefix {
                case "-": removed.append(Line(number: old, text: text)); old += 1
                case "+": added.append(Line(number: new, text: text)); new += 1
                case " ":
                    flush()
                    pair(Line(number: old, text: text), Line(number: new, text: text), changed: false)
                    old += 1; new += 1
                case "\\":
                    if !added.isEmpty { added[added.count - 1].noNewline = true }
                    else if !removed.isEmpty { removed[removed.count - 1].noNewline = true }
                    else { rows.append(.note(old: true, new: true, text: "No newline at end of file")) }
                default:
                    flush()
                    rows.append(.note(old: true, new: true, text: String(raw)))
                }
            }
        }
        flush()
        self.rows = rows
    }
}

extension WorkspaceChanges {
    /// Read from the patch's old snapshot, including branch comparisons where the
    /// user's checked-out file can contain entirely different text.
    func contextLines(for file: WorkspaceFile) async throws -> [String] {
        try await Self.background {
            let text = try Self.git(root, ["cat-file", "blob", comparison.oldObject + file.path])
            return text.gitLines.map(String.init)
        }
    }
}
