import Foundation

/// A change to the draft that keeps its Markdown lists well formed, applied as one undoable edit.
struct ComposerListEdit: Equatable {
    /// The UTF-16 range of the draft the edit replaces.
    let range: NSRange
    let replacement: String
    /// The selection after the edit.
    let selection: NSRange
}

/// Continues, nests, and ends the bulleted and numbered Markdown lists of a draft.
///
/// Each edit returns nil when it does not apply, so the editor does what the key does elsewhere. Numbered
/// lists are renumbered as their items move: a top-level list from its first number, a nested one from 1.
/// Columns are UTF-16 offsets, as AppKit measures them.
struct ComposerLists {
    private struct Line: Equatable {
        var text: String
        var ending: String
        let fenced: Bool
        var length: Int { text.utf16.count + ending.utf16.count }
    }

    private let original: [Line]
    private var lines: [Line]
    private var start: Position
    private var end: Position

    private struct Position: Equatable {
        var line: Int
        var column: Int
    }

    /// - Parameters:
    ///   - text: The draft.
    ///   - selection: The selected UTF-16 range of `text`.
    init(_ text: String, selection: NSRange) {
        // Keep the original terminator on each line. A CRLF is a single
        // Character, but occupies two units of the editor's selection.
        var fence: (marker: Character, length: Int)?
        let lines = MarkdownLines(text).map { line, ending in
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            let wasOpen = fence != nil
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix { $0 == marker }
                let rest = trimmed[run.endIndex...]
                if let open = fence {
                    if marker == open.marker, run.count >= open.length, rest.allSatisfy(\.isWhitespace) {
                        fence = nil
                    }
                } else if run.count >= 3, marker != "`" || !rest.contains(marker) {
                    fence = (marker, run.count)
                }
            }
            return Line(text: String(line), ending: String(ending), fenced: wasOpen || fence != nil)
        }
        original = lines
        self.lines = lines
        start = Self.position(of: selection.location, in: lines)
        end = Self.position(of: NSMaxRange(selection), in: lines)
    }

    /// Reject ordinary backspaces before scanning for fences, parents
    /// and siblings throughout a long paste. The full list edit still
    /// decides whether this line is an actual item.
    static func mayRemoveMarker(in text: NSString, at caret: Int) -> Bool {
        guard caret > 0, caret <= text.length else { return false }
        let previous = text.character(at: caret - 1)
        guard previous == 32 || previous == 9 else { return false }
        let start = text.lineRange(for: NSRange(location: caret - 1, length: 0)).location
        let prefix = text.substring(with: NSRange(location: start, length: caret - start))
        return Marker(prefix)?.length == caret - start
    }

    /// Whether the selection includes a list item, so Tab and Shift-Tab nest and unnest it.
    var selectsItem: Bool { selectedLines.contains { item($0) != nil } }

    /// Starts a new item after the caret's, carrying the text after the caret into it. At an empty item,
    /// unnests it, or ends the list there if it is not nested.
    func newline() -> ComposerListEdit? { edited { $0.breakItem() } }

    /// Nests the selected items, and the items nested in them, in the item before the first.
    func nest() -> ComposerListEdit? { edited { $0.shift(nesting: true) } }

    /// Moves the selected items, and the items nested in them, out to the level of the item they are nested in.
    func unnest() -> ComposerListEdit? { edited { $0.shift(nesting: false) } }

    /// At the start of an item's text, unnests the item, or removes its marker if it is not nested.
    func deleteBackward() -> ComposerListEdit? { edited { $0.removeMarker() } }

    private func edited(_ change: (inout Self) -> Bool) -> ComposerListEdit? {
        var copy = self
        guard change(&copy) else { return nil }
        return copy.edit
    }

    private mutating func breakItem() -> Bool {
        guard start == end, let marker = item(start.line), start.column >= marker.length else { return false }
        let line = lines[start.line].text as NSString
        if line.substring(from: marker.length).allSatisfy(\.isWhitespace) {
            if marker.indent > 0 { return shift(nesting: false) }
            splice(start.line, at: 0, removing: line.length, inserting: "")
            renumber(around: start.line)
            return true
        }
        let symbol = marker.number.map { "\($0 + 1)\(marker.delimiter)" } ?? marker.delimiter
        let prefix = line.substring(to: marker.whitespace) + symbol + marker.spacing
        let ending = lines[start.line].ending
        lines[start.line].text = line.substring(to: start.column)
        if ending.isEmpty {
            lines[start.line].ending = start.line > 0 ? lines[start.line - 1].ending : "\n"
        }
        let next = Line(text: prefix + line.substring(from: start.column), ending: ending, fenced: false)
        lines.insert(next, at: start.line + 1)
        start = Position(line: start.line + 1, column: prefix.utf16.count)
        end = start
        renumber(around: start.line)
        return true
    }

    private mutating func shift(nesting: Bool) -> Bool {
        guard let first = selectedLines.first(where: { item($0) != nil }), let marker = item(first) else { return false }
        let target: Int
        if nesting {
            guard let sibling = previousSibling(of: first, indent: marker.indent) else { return false }
            target = sibling.contentColumn
        } else {
            guard marker.indent > 0 else { return false }
            target = parent(of: first, indent: marker.indent)?.indent ?? 0
        }
        for line in subtree(first...selectedLines.upperBound, below: marker.indent) {
            reindent(line, by: target - marker.indent)
        }
        renumber(around: first)
        return true
    }

    private mutating func removeMarker() -> Bool {
        guard start == end, let marker = item(start.line), start.column == marker.length else { return false }
        if marker.indent > 0 { return shift(nesting: false) }
        splice(start.line, at: 0, removing: marker.length, inserting: "")
        renumber(around: start.line)
        return true
    }

    /// The lines the selection covers. A selection ending at the start of a line leaves that line out.
    private var selectedLines: ClosedRange<Int> {
        start.line...(end.line > start.line && end.column == 0 ? end.line - 1 : end.line)
    }

    private func item(_ line: Int) -> Marker? { lines[line].fenced ? nil : Marker(lines[line].text) }

    private func isBlank(_ line: Int) -> Bool { lines[line].text.allSatisfy(\.isWhitespace) }

    /// The item before `line` at `indent` in the same list, past the lines nested in it.
    private func previousSibling(of line: Int, indent: Int) -> Marker? {
        for index in stride(from: line - 1, through: 0, by: -1) where !isBlank(index) {
            let columns = Marker.indent(of: lines[index].text)
            if columns > indent { continue }
            return columns == indent ? item(index) : nil
        }
        return nil
    }

    /// The nearest item above `line` that is indented less than `indent`, which the line is nested in.
    private func parent(of line: Int, indent: Int) -> Marker? {
        for index in stride(from: line - 1, through: 0, by: -1) where !isBlank(index) {
            if Marker.indent(of: lines[index].text) >= indent { continue }
            return item(index)
        }
        return nil
    }

    /// `range` and the lines after it indented more than `indent`, which belong to its last item.
    private func subtree(_ range: ClosedRange<Int>, below indent: Int) -> ClosedRange<Int> {
        var last = range.upperBound
        for index in (last + 1)..<lines.count where !isBlank(index) {
            guard Marker.indent(of: lines[index].text) > indent else { break }
            last = index
        }
        return range.lowerBound...last
    }

    private mutating func reindent(_ line: Int, by shift: Int) {
        guard shift != 0, !isBlank(line) else { return }
        let text = lines[line].text
        let whitespace = text.utf16.count - text.drop { $0 == " " || $0 == "\t" }.utf16.count
        let columns = max(0, Marker.indent(of: text) + shift)
        splice(line, at: 0, removing: whitespace, inserting: String(repeating: " ", count: columns))
    }

    /// Numbers the numbered lists around `line` in order, from the nearest text above that is not in a list
    /// to the nearest below.
    private mutating func renumber(around line: Int) {
        func inList(_ index: Int) -> Bool {
            !lines[index].fenced && (isBlank(index) || Marker.indent(of: lines[index].text) > 0 || Marker(lines[index].text) != nil)
        }
        guard lines.indices.contains(line), inList(line) else { return }
        var first = line, last = line
        while first > 0, inList(first - 1) { first -= 1 }
        while last < lines.count - 1, inList(last + 1) { last += 1 }
        // Each open list, outermost first: its indent, its delimiter or nil if bulleted, and its next number.
        var levels: [(indent: Int, delimiter: String?, next: Int)] = []
        for index in first...last where !isBlank(index) {
            guard let marker = Marker(lines[index].text) else {
                // Text in an item ends the lists nested at or past its indent.
                let columns = Marker.indent(of: lines[index].text)
                while let level = levels.last, level.indent >= columns { levels.removeLast() }
                continue
            }
            while let level = levels.last, level.indent > marker.indent { levels.removeLast() }
            let delimiter = marker.number == nil ? nil : marker.delimiter
            if let level = levels.last, level.indent == marker.indent, level.delimiter != delimiter {
                levels.removeLast()
            }
            if levels.last?.indent != marker.indent {
                levels.append((marker.indent, delimiter, levels.isEmpty ? marker.number ?? 1 : 1))
            }
            guard let number = marker.number else { continue }
            let wanted = levels[levels.count - 1].next
            levels[levels.count - 1].next += 1
            if number != wanted { splice(index, at: marker.whitespace, removing: marker.digits, inserting: String(wanted)) }
        }
    }

    /// Replaces UTF-16 `count` units at `column` of `line`, moving the selection with the text after them.
    private mutating func splice(_ line: Int, at column: Int, removing count: Int, inserting text: String) {
        lines[line].text = (lines[line].text as NSString).replacingCharacters(in: NSRange(location: column, length: count), with: text)
        let inserted = text.utf16.count
        for point in [\Self.start, \Self.end] where self[keyPath: point].line == line {
            let old = self[keyPath: point].column
            if old >= column + count {
                self[keyPath: point].column = old + inserted - count
            } else if old > column {
                self[keyPath: point].column = column + min(old - column, inserted)
            }
        }
    }

    /// The changed lines as one replacement, or nil if no text changed.
    private var edit: ComposerListEdit? {
        guard lines != original else { return nil }
        let shorter = min(lines.count, original.count)
        var prefix = 0
        while prefix < shorter, lines[prefix] == original[prefix] { prefix += 1 }
        var suffix = 0
        while prefix + suffix < shorter, lines[lines.count - 1 - suffix] == original[original.count - 1 - suffix] { suffix += 1 }
        let location = original[..<prefix].reduce(0) { $0 + $1.length }
        let length = original[prefix..<(original.count - suffix)].reduce(0) { $0 + $1.length }
        var replacement = ""
        for line in lines[prefix..<(lines.count - suffix)] {
            replacement += line.text
            replacement += line.ending
        }
        let selection = offset(of: start)
        return ComposerListEdit(range: NSRange(location: location, length: length), replacement: replacement,
                                selection: NSRange(location: selection, length: offset(of: end) - selection))
    }

    private func offset(of position: Position) -> Int {
        lines[..<position.line].reduce(0) { $0 + $1.length } + position.column
    }

    private static func position(of offset: Int, in lines: [Line]) -> Position {
        var remaining = max(0, offset)
        for (index, line) in lines.enumerated() {
            if remaining < line.length || index == lines.count - 1 {
                return Position(line: index, column: min(remaining, line.text.utf16.count))
            }
            remaining -= line.length
        }
        return Position(line: 0, column: 0)
    }
}

/// The marker that opens a list item: its indent, bullet or number, and the space after it.
private struct Marker {
    /// Columns of indent, a tab reaching the next multiple of four.
    let indent: Int
    /// The UTF-16 length of the indent.
    let whitespace: Int
    let number: Int?
    /// The UTF-16 length of the number.
    let digits: Int
    /// The bullet, or what follows the number.
    let delimiter: String
    let spacing: String
    /// The UTF-16 length of the indent, marker, and spacing, where the item's text starts.
    let length: Int

    /// The column the item's text starts at, where the items nested in it align.
    var contentColumn: Int { indent + digits + delimiter.utf16.count + spacing.utf16.count }

    init?(_ line: String) {
        var rest = line.drop { $0 == " " || $0 == "\t" }
        let leading = line[..<rest.startIndex]
        indent = Self.indent(of: line)
        whitespace = leading.utf16.count
        let numerals = rest.prefix { ("0"..."9").contains($0) }
        if numerals.isEmpty {
            guard let bullet = rest.first, "-*+".contains(bullet) else { return nil }
            number = nil
            delimiter = String(bullet)
        } else {
            guard numerals.count <= 9, let delimiter = rest.dropFirst(numerals.count).first, ".)".contains(delimiter) else { return nil }
            number = Int(numerals)
            self.delimiter = String(delimiter)
            rest = rest.dropFirst(numerals.count)
        }
        digits = numerals.count
        rest = rest.dropFirst()
        let spacing = rest.prefix { $0 == " " || $0 == "\t" }
        guard !spacing.isEmpty else { return nil }
        self.spacing = String(spacing)
        length = line.utf16.count - rest.dropFirst(spacing.count).utf16.count
    }

    /// The columns of `line`'s indent.
    static func indent(of line: String) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { columns, space in space == "\t" ? (columns / 4 + 1) * 4 : columns + 1 }
    }
}
