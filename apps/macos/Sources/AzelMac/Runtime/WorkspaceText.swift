import Foundation

/// Search results and file previews need the same text and line coordinates.
/// Only treat NUL-containing bytes as text with an explicit Unicode signature.
enum WorkspaceText {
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
