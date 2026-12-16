import Foundation

/// Splits a message's Markdown into runs of top-level blocks that parse the same on their own.
///
/// Each run gets its own parser and views, so a streamed reply reparses and redraws only its last run
/// instead of the whole message on every update. Splits happen only where CommonMark always starts a new
/// top-level block: after a blank line, outside a fence, before a complete, unindented line that cannot
/// continue a list or quote. Constructs that reach across blank lines, such as link reference
/// definitions, multi-line HTML and display math, keep the message whole.
enum TranscriptSegments {
    /// Runs shorter than this many UTF-8 bytes keep collecting blocks, so short messages stay one run.
    static let minimumLength = 1_500

    /// Link extraction and the source-range walk use plain CommonMark.
    /// Only the display parser interprets math across blank lines.
    enum Syntax { case display, commonMark }

    /// The runs of `source` in order. Joined with blank lines, they parse to the same top-level blocks.
    static func split(_ source: String, minimumLength: Int = Self.minimumLength, syntax: Syntax = .display) -> [Substring] {
        guard source.utf8.count > minimumLength else { return [source[...]] }
        var text = source
        // Byte offsets map back to string indices in constant time only in native UTF-8 storage.
        text.makeContiguousUTF8()
        let runs = text.utf8.withContiguousStorageIfAvailable { Self.runs(in: $0, minimumLength: minimumLength, syntax: syntax) } ?? []
        guard runs.count > 1 else { return [source[...]] }
        let utf8 = text.utf8
        return runs.map { run in
            text[utf8.index(utf8.startIndex, offsetBy: run.lowerBound)..<utf8.index(utf8.startIndex, offsetBy: run.upperBound)]
        }
    }

    private typealias Bytes = UnsafeBufferPointer<UInt8>
    private typealias Line = Slice<Bytes>

    private struct Fence {
        let marker: UInt8
        let length: Int
        let indented: Bool
    }

    /// Byte ranges of each run. Every boundary falls at a line start or before a line break, which are
    /// always `Character` boundaries.
    private static func runs(in bytes: Bytes, minimumLength: Int, syntax: Syntax) -> [Range<Int>] {
        guard !spansBlankLines(bytes, syntax: syntax) else { return [] }
        var runs: [Range<Int>] = []
        var start = 0
        var fence: Fence?
        var afterBlank = false
        var lineStart = 0
        // The unterminated last line may still grow, so only complete lines start a run.
        while let newline = bytes[lineStart...].firstIndex(of: .newline) {
            let line = bytes[lineStart..<newline]
            if let open = fence {
                // An indented fence may belong to a list item, which an unindented line ends along with the
                // fence. Without tracking containers that is indistinguishable from code, so stop splitting.
                if open.indented, let first = line.first, !isSpace(first) { break }
                if closesFence(line, open) { fence = nil }
                afterBlank = false
            } else if line.allSatisfy(isSpace) {
                afterBlank = true
            } else {
                if afterBlank, lineStart - start >= minimumLength, startsBlock(line) {
                    var end = lineStart
                    while end > start, bytes[end - 1] == .newline || bytes[end - 1] == .carriageReturn { end -= 1 }
                    runs.append(start..<end)
                    start = lineStart
                }
                fence = opensFence(line)
                afterBlank = false
            }
            lineStart = newline + 1
        }
        runs.append(start..<bytes.count)
        return runs
    }

    /// Whether the text may contain a construct whose meaning depends on text across a blank line:
    /// display math, a reference or footnote definition, or an HTML block that blank lines don't end.
    private static func spansBlankLines(_ bytes: Bytes, syntax: Syntax) -> Bool {
        // Parenthesized TeX can cross paragraphs. Keep single-line math
        // and Swift string interpolation eligible for ordinary splits.
        var parenthesisOpen = false
        var crossedLine = false
        for index in bytes.indices {
            let rest = bytes[(index + 1)...]
            switch bytes[index] {
            case UInt8(ascii: "$") where syntax == .display: if rest.first == UInt8(ascii: "$") { return true }
            case UInt8(ascii: "]"): if rest.first == UInt8(ascii: ":") { return true }
            case UInt8(ascii: "\\") where syntax == .display:
                if rest.first == UInt8(ascii: "[") || hasPrefix(rest, "begin") { return true }
                if rest.first == UInt8(ascii: "(") { parenthesisOpen = true }
                if rest.first == UInt8(ascii: ")") {
                    if crossedLine { return true }
                    parenthesisOpen = false
                }
            case .newline, .carriageReturn:
                crossedLine = parenthesisOpen
            case UInt8(ascii: "<"):
                if rest.first == UInt8(ascii: "!") || rest.first == UInt8(ascii: "?") { return true }
                if htmlBlockTags.contains(where: { hasPrefix(rest, $0) }) { return true }
            default: break
            }
        }
        return false
    }

    /// Tags that open HTML blocks which only their closing tag ends, not a blank line.
    private static let htmlBlockTags: [StaticString] = ["script", "pre", "style", "textarea"]

    /// Whether an unindented line after a blank line begins a new top-level block, rather than
    /// continuing a list, a block quote, or an indented code block.
    private static func startsBlock(_ line: Line) -> Bool {
        guard let first = line.first, !isSpace(first), first != UInt8(ascii: ">") else { return false }
        let marker: Line.Index
        if first == UInt8(ascii: "-") || first == UInt8(ascii: "*") || first == UInt8(ascii: "+") {
            marker = line.startIndex
        } else {
            let digits = line.prefix(while: isDigit).count
            guard (1...9).contains(digits), line.startIndex + digits < line.endIndex,
                  [UInt8(ascii: "."), UInt8(ascii: ")")].contains(line[line.startIndex + digits]) else { return true }
            marker = line.startIndex + digits
        }
        // A marker followed by a space, a tab or nothing starts a list item.
        guard let after = line[(marker + 1)...].first else { return false }
        return !isSpace(after)
    }

    private static func opensFence(_ line: Line) -> Fence? {
        let indent = line.prefix { $0 == UInt8(ascii: " ") }.count
        let content = line.dropFirst(indent)
        guard indent <= 3, let marker = content.first, marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
        let length = content.prefix { $0 == marker }.count
        // A backtick fence's info string cannot contain backticks.
        guard length >= 3, marker == UInt8(ascii: "~") || !content.dropFirst(length).contains(marker) else { return nil }
        return Fence(marker: marker, length: length, indented: indent > 0)
    }

    private static func closesFence(_ line: Line, _ open: Fence) -> Bool {
        let indent = line.prefix { $0 == UInt8(ascii: " ") }.count
        guard indent <= 3 else { return false }
        let content = line.dropFirst(indent)
        let run = content.prefix { $0 == open.marker }.count
        return run >= open.length && content.dropFirst(run).allSatisfy(isSpace)
    }

    /// Spaces and tabs, which make a line blank or indented, and the carriage return of a CRLF break.
    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == .carriageReturn
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    /// Whether `bytes` starts with the lowercase ASCII `word`, ignoring letter case.
    private static func hasPrefix(_ bytes: Line, _ word: StaticString) -> Bool {
        word.withUTF8Buffer { word in
            bytes.count >= word.count && zip(bytes, word).allSatisfy { $0 | 0x20 == $1 }
        }
    }
}

private extension UInt8 {
    static let newline = UInt8(ascii: "\n")
    static let carriageReturn = UInt8(ascii: "\r")
}
