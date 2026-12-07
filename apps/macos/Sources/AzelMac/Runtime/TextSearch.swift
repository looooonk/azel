import Darwin

extension String {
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
