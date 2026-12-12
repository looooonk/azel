/// CommonMark treats LF, CR and CRLF as line endings. Find them by byte so
/// long paragraphs need no character-by-character scan. Each terminator is
/// one Swift character, including CRLF. Preserve the final empty line.
struct MarkdownLines: Sequence, IteratorProtocol {
    private var remaining: Substring?

    init(_ text: String) {
        var source = text
        source.makeContiguousUTF8()
        remaining = source[...]
    }

    mutating func next() -> (text: Substring, ending: Substring)? {
        guard let rest = remaining else { return nil }
        guard let end = rest.utf8.firstIndex(where: { $0 == 10 || $0 == 13 }) else {
            remaining = nil
            return (rest, rest.suffix(0))
        }
        let next = rest.index(after: end)
        remaining = rest[next...]
        return (rest[..<end], rest[end..<next])
    }
}
