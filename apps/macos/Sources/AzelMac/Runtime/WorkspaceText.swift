import Foundation

/// Search results and file previews need the same text and line coordinates.
/// Only treat NUL-containing bytes as text with an explicit Unicode signature.
enum WorkspaceText {
    /// Visit lines that start before the given UTF-16 offset, reporting the
    /// content range and the position after its terminator. A final newline
    /// ends the last line without creating an extra line in a patch.
    static func forEachLine(in text: String, startingBefore limit: Int? = nil,
                            _ visit: (NSRange, Int) -> Void) {
        let length = text.utf16.count
        let limit = min(limit ?? length, length)
        // Files with ASCII content need only CR, LF and CRLF. Avoid a
        // Foundation call per row when locating a hit deep in a log.
        if text.utf8.count == length, text.utf8.withContiguousStorageIfAvailable({ bytes -> Void in
            var start = 0
            while start < limit {
                var end = start
                while end < length && bytes[end] != 10 && bytes[end] != 13 { end += 1 }
                var next = end
                if end < length {
                    next += 1
                    if bytes[end] == 13 && next < length && bytes[next] == 10 { next += 1 }
                }
                visit(NSRange(location: start, length: end - start), next)
                start = next
            }
        }) != nil { return }

        let source = text as NSString
        var start = 0
        while start < limit {
            var end = 0, next = 0
            source.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: start, length: 0))
            visit(NSRange(location: start, length: end - start), next)
            start = next
        }
    }

    // Data.contains walks individual bytes through Foundation on macOS. A
    // contiguous scan also handles Data slices without copying the buffer.
    static func containsNUL(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return false }
            return memchr(start, 0, bytes.count) != nil
        }
    }

    static func decode(_ data: Data) -> String? {
        let text: String?
        if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) {
            guard data.count.isMultiple(of: 4) else { return nil }
            text = String(data: data, encoding: .utf32)
        } else if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            guard data.count.isMultiple(of: 2) else { return nil }
            text = String(data: data, encoding: .utf16)
        } else {
            guard !containsNUL(data) else { return nil }
            let bytes = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
            return String(data: bytes, encoding: .utf8)
        }
        guard let text, !text.utf8.contains(0) else { return nil }
        return text
    }
}
