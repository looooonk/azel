import Darwin
import Foundation

extension String {
    /// JSON and TextKit can return strings backed by NSString. Transcode
    /// them in one pass before repeated byte searches and indexing.
    var nativeUTF8: String {
        if isContiguousUTF8 { return self }
        if let bytes = data(using: .utf8) { return String(decoding: bytes, as: UTF8.self) }
        var copy = self
        copy.makeContiguousUTF8()
        return copy
    }

    /// Whether the UTF-8 bytes of `pattern` occur in the string.
    ///
    /// `contains(_:)` compares `Character`s, which runs grapheme breaking over the whole text. Transcript
    /// code checks each streamed update of a reply, so it compares bytes instead.
    func containsBytes(_ pattern: StaticString) -> Bool {
        utf8.withContiguousStorageIfAvailable { text in
            pattern.withUTF8Buffer { memmem(text.baseAddress, text.count, $0.baseAddress, $0.count) != nil }
        } ?? contains(pattern.description)
    }
}

extension StringProtocol {
    /// Canonically equivalent Unicode can have different source offsets.
    /// Cache entries tied to positions must compare the actual bytes.
    func hasSameUTF8(as other: Self) -> Bool {
        guard utf8.count == other.utf8.count else { return false }
        if isEmpty { return true }
        let comparison = utf8.withContiguousStorageIfAvailable { left in
            other.utf8.withContiguousStorageIfAvailable { right in
                guard let a = left.baseAddress, let b = right.baseAddress else { return false }
                return a == b || memcmp(a, b, left.count) == 0
            }
        }
        if let comparison, let equal = comparison { return equal }
        return utf8.elementsEqual(other.utf8)
    }
}

/// Case-insensitive byte search for plain ASCII. Use Foundation whenever
/// byte and UTF-16 offsets differ, or locale-specific casing can matter.
struct ASCIISearch {
    private let word: [UInt8]
    private let fallback: [Int]

    init?(_ query: String, locale: Locale) {
        guard !query.isEmpty, query.utf8.count <= 4_096,
              query.utf8.allSatisfy({ $0 < 128 && $0 != 10 && $0 != 13 }) else { return nil }
        let word = Array(query.lowercased().utf8)
        // For example, Turkish pairs uppercase I with dotless ı.
        if word.contains(UInt8(ascii: "i")),
           "I".range(of: "i", options: .caseInsensitive, locale: locale) == nil { return nil }
        self.word = word

        // KMP stores the longest prefix that can still match after a
        // mismatch. Repeated prefixes cost linear time even on long lines.
        var lengths = Array(repeating: 0, count: word.count)
        var matched = 0
        for index in 1..<word.count {
            while matched > 0 && word[matched] != word[index] { matched = lengths[matched - 1] }
            if word[matched] == word[index] { matched += 1 }
            lengths[index] = matched
        }
        fallback = lengths
    }

    func firstMatch(in bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Int? {
        guard range.count >= word.count else { return nil }
        // Skip 16 starts at a time when no partial match crosses the block.
        // A candidate must match the first and last bytes. Ignoring the ASCII
        // case bit can admit punctuation too, so KMP checks every candidate.
        let last = word.count - 1
        let firstByte = SIMD16<UInt8>(repeating: word[0])
        let lastByte = SIMD16<UInt8>(repeating: word[last])
        let caseMask = SIMD16<UInt8>(repeating: 0xdf)
        let buffer = UnsafeRawBufferPointer(bytes)
        var index = range.lowerBound
        var matched = 0
        while index < range.upperBound {
            if matched == 0 {
                while index <= range.upperBound - last - 16 {
                    let starts = buffer.loadUnaligned(fromByteOffset: index, as: SIMD16<UInt8>.self)
                    let ends = buffer.loadUnaligned(fromByteOffset: index + last, as: SIMD16<UInt8>.self)
                    let difference = (firstByte ^ starts) | (lastByte ^ ends)
                    if (difference & caseMask).min() == 0 { break }
                    index += 16
                }
            }
            let limit = min(index + 16, range.upperBound)
            while index < limit {
                let byte = bytes[index]
                let upper = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                let lower = upper ? byte + (UInt8(ascii: "a") - UInt8(ascii: "A")) : byte
                while matched > 0 && word[matched] != lower { matched = fallback[matched - 1] }
                if word[matched] == lower { matched += 1 }
                if matched == word.count { return index + 1 - matched }
                index += 1
            }
        }
        return nil
    }
}

/// Reuse one pattern across all files in a workspace search.
struct TextQuery {
    private let word: String
    private let locale: Locale
    private let ascii: ASCIISearch?

    init(_ word: String, locale: Locale = .current) {
        self.word = word
        self.locale = locale
        ascii = ASCIISearch(word, locale: locale)
    }

    func firstRange(in text: String) -> Range<String.Index>? {
        // An empty match result is different from unavailable storage.
        if let ascii, text.utf8.count == text.utf16.count,
           let found = text.utf8.withContiguousStorageIfAvailable({ ascii.firstMatch(in: $0, range: $0.indices) }) {
            guard let start = found else { return nil }
            return String.Index(utf16Offset: start, in: text)..<String.Index(utf16Offset: start + word.utf8.count, in: text)
        }
        return text.range(of: word, options: .caseInsensitive, locale: locale)
    }
}
