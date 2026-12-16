import AppKit

extension NSTextStorage {
    /// TextKit uses UTF-16. Converting a bridged string one scalar at a
    /// time dominated edits to long pastes, especially with emoji.
    func draftSource(startingAt start: Int = 0) -> String {
        let count = length - start
        if count < TranscriptSegments.minimumLength {
            var source = start == 0 ? string : mutableString.substring(from: start)
            source.makeContiguousUTF8()
            return source
        }
        var units = [UInt16](repeating: 0, count: count)
        mutableString.getCharacters(&units, range: NSRange(location: start, length: count))
        return String(decoding: units, as: UTF16.self)
    }
}

extension ComposerMarkdown {
    /// Only restart at a boundary that parses independently both before
    /// and after the edit. A paste can create a reference definition or
    /// close a fence that changes how earlier text was interpreted.
    static func stablePrefix(in previous: String, now current: String, before change: Int) -> Int {
        guard change >= TranscriptSegments.minimumLength else { return 0 }
        if !current.utf8.contains(10), !current.utf8.contains(13),
           !previous.utf8.contains(10), !previous.utf8.contains(13) {
            return plainPrefix(of: current, before: change)
        }
        func start(in text: String) -> Int {
            // Complete the last line for boundary detection only. We check
            // the split again on every edit as its first characters change.
            guard !text.utf8.contains(13) else { return 0 }
            let input = text + "\n"
            let limit = String.Index(utf16Offset: min(change, input.utf16.count), in: input)
            let part = TranscriptSegments.split(input).last { $0.startIndex <= limit }
            return part?.startIndex.utf16Offset(in: input) ?? 0
        }
        let currentStart = start(in: current)
        // When adding or deleting an independent final block, the shorter
        // draft ends at the boundary. It has no final block to split off.
        if currentStart == change, previous.utf16.count == change { return change }
        guard currentStart > 0 || current.utf16.count == change else { return 0 }
        let previousStart = start(in: previous)
        if previousStart == change, current.utf16.count == change { return change }
        return currentStart == previousStart ? currentStart : 0
    }

    /// A single paragraph may have no block boundaries at all. If it
    /// starts with ordinary words, keep the last word before any markup
    /// in the parse so delimiters retain their original left context.
    private static func plainPrefix(of text: String, before change: Int) -> Int {
        var word = 0
        var afterSpace = false
        for (index, byte) in text.utf8.prefix(change).enumerated() {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"):
                if afterSpace { word = index }
            case UInt8(ascii: " "), UInt8(ascii: ","), UInt8(ascii: "."), UInt8(ascii: "0")...UInt8(ascii: "9"):
                if index == 0 { return 0 }
            default: return word
            }
            // Up to this point all characters are ASCII, so the byte index
            // also locates the word in TextKit's UTF-16 storage.
            afterSpace = byte == UInt8(ascii: " ")
        }
        return word
    }

    /// Extending the last word cannot open or close emphasis, fences or
    /// list markers. Carry the same formatting into the new text without
    /// re-laying out a whole block, e.g. a single list with 500 items.
    static func continueWord(in storage: NSTextStorage, from old: String, to text: String, at start: Int) -> Bool {
        let before = old.utf16.count
        guard start >= TranscriptSegments.minimumLength, start <= before,
              max(before, storage.length) - start <= 256 else { return false }
        func letter(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit), scalar.isASCII else { return false }
            return scalar.properties.isAlphabetic
        }
        func plain(_ suffix: String.UTF16View.SubSequence) -> Bool {
            suffix.allSatisfy { unit in
                guard let scalar = Unicode.Scalar(unit), scalar.isASCII else { return false }
                return scalar == " " || ("0"..."9").contains(scalar) || scalar.properties.isAlphabetic
            }
        }
        let source = storage.mutableString
        var wordEnd = start
        if wordEnd > 0, Unicode.Scalar(source.character(at: wordEnd - 1)) == " " { wordEnd -= 1 }
        guard wordEnd > 0, letter(source.character(at: wordEnd - 1)),
              plain(old.utf16.suffix(before - start)), plain(text.utf16.suffix(storage.length - start)),
              !text.containsBytes("]:"), !text.containsBytes("<") else { return false }
        if start < storage.length {
            let attributes = storage.attributes(at: wordEnd - 1, effectiveRange: nil)
            storage.setAttributes(attributes, range: NSRange(location: start, length: storage.length - start))
        }
        return true
    }
}
