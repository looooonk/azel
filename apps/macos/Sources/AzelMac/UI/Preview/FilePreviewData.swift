import AppKit
import UniformTypeIdentifiers

struct PreviewSource {
    let id = UUID()
    let text: String
    let lines: Lines

    /// A plain log can have hundreds of thousands of lines. Keep ranges in one
    /// string and create attributed strings only for rows the reader visits.
    struct Lines: RandomAccessCollection {
        let source: NSString
        let ranges: [NSRange]
        let styled: NSAttributedString?

        var startIndex: Int { 0 }
        var endIndex: Int { ranges.count }

        subscript(index: Int) -> AttributedString {
            let range = ranges[index]
            if let styled { return AttributedString(styled.attributedSubstring(from: range)) }
            return AttributedString(source.substring(with: range))
        }
    }

    init(_ text: String, ext: String, dark: Bool) {
        self.text = text
        let source = text as NSString
        var ranges: [NSRange] = []
        var offset = 0, end = 0
        while offset < source.length {
            var next = 0
            source.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: offset, length: 0))
            ranges.append(NSRange(location: offset, length: end - offset))
            offset = next
        }
        lineCount = ranges.count
        if text.isEmpty || end < offset { ranges.append(NSRange(location: offset, length: 0)) }
        let styled = PreviewHighlighter.shared.highlight(text, ext: ext, dark: dark)
        lines = Lines(source: source, ranges: ranges, styled: styled)
    }

    /// The empty editable line after a final newline is not a line in a Git patch.
    let lineCount: Int

    func lineText(at index: Int?) -> String? {
        guard let index, lines.indices.contains(index) else { return nil }
        return lines.source.substring(with: lines.ranges[index])
    }

    func matchingLines(_ query: String, locale: Locale = .current) -> [Int] {
        guard !query.isEmpty else { return [] }
        if text.utf8.count == lines.source.length, let ascii = ASCIISearch(query, locale: locale),
           let matches = text.utf8.withContiguousStorageIfAvailable({ matchingLines(ascii, in: $0) }) {
            return matches
        }

        var hits: [Int] = []
        var index = 0
        var consecutive = false
        while index < lines.count {
            if (!consecutive || index.isMultiple(of: 256)), Task.isCancelled { return [] }
            // Skip whole runs of nonmatching lines in a single localized
            // search. After a hit try one row, so dense matches stay cheap.
            let limit = min(index + (consecutive ? 1 : 256), lines.count)
            let start = lines.ranges[index].location
            let end = NSMaxRange(lines.ranges[limit - 1])
            let range = NSRange(location: start, length: end - start)
            let match = lines.source.range(of: query, options: .caseInsensitive, range: range, locale: locale)
            guard match.location != NSNotFound else {
                index = limit
                consecutive = false
                continue
            }
            while index < limit, NSMaxRange(lines.ranges[index]) <= match.location { index += 1 }
            if index < limit, lines.ranges[index].location <= match.location,
               NSMaxRange(match) <= NSMaxRange(lines.ranges[index]) {
                hits.append(index)
            }
            index += 1
            consecutive = true
        }
        return hits
    }

    private func matchingLines(_ search: ASCIISearch, in bytes: UnsafeBufferPointer<UInt8>) -> [Int] {
        var hits: [Int] = []
        for (index, line) in lines.ranges.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { return [] }
            if search.firstMatch(in: bytes, range: line.location..<NSMaxRange(line)) != nil { hits.append(index) }
        }
        return hits
    }

    static func read(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 4_000_000
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw DesktopError("This file is too large for the text preview.") }
        guard let text = WorkspaceText.decode(data) else {
            throw DesktopError("This file can be viewed with its default application.")
        }
        return text
    }
}

enum PreviewDiffScope: String, CaseIterable { case unstaged = "Unstaged", staged = "Staged" }

struct PreviewDiff {
    struct Row: Identifiable {
        enum Kind { case context, removed, added }
        let id: Int
        let before: Int?
        let after: Int?
        let kind: Kind
    }
    struct Hunk {
        let before: Range<Int>
        let after: Range<Int>
    }
    let before: PreviewSource
    let after: PreviewSource
    let hunks: [Hunk]

    static func load(file: PreviewFile, scope: PreviewDiffScope, dark: Bool) throws -> Self {
        let directory = file.url.deletingLastPathComponent().path
        let name = file.name
        func revision(_ ref: String) throws -> String {
            let spec = ref + ":./" + name
            // A newly added or removed file has an empty side.
            let blob = try WorkspaceChanges.run(directory, ["cat-file", "blob", spec], limit: 4_000_000)
            guard !blob.truncated else { throw DesktopError("This file is too large for the text preview.") }
            guard blob.status == 0 else { return "" }
            if let text = WorkspaceText.decode(blob.data) { return text }
            // Retain best-effort display of older text revisions with invalid UTF-8.
            guard !WorkspaceText.containsNUL(blob.data) else {
                throw DesktopError("This revision cannot be previewed as text.")
            }
            return String(decoding: blob.data, as: UTF8.self)
        }
        let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--unified=0"]
        let (old, patch) = try WorkspaceChanges.concurrently({
            try revision(scope == .staged ? "HEAD" : "")
        }, {
            try WorkspaceChanges.git(directory, args + (scope == .staged ? ["--cached"] : []) + ["--", name])
        })
        let new = try scope == .staged ? revision("") : (FileManager.default.fileExists(atPath: file.url.path) ? PreviewSource.read(file.url) : "")
        var hunks: [Hunk] = []
        for line in patch.gitLines where line.hasPrefix("@@ ") {
            let coordinates = line.split(separator: " ")
            func range(_ coordinate: Substring) -> Range<Int>? {
                let parts = coordinate.dropFirst().split(separator: ",")
                guard let first = parts.first, let start = Int(first) else { return nil }
                let count = parts.count == 2 ? Int(parts[1]) ?? 0 : 1
                let offset = max(0, count == 0 ? start : start - 1)
                return offset..<(offset + count)
            }
            if coordinates.count > 3, let left = range(coordinates[1]), let right = range(coordinates[2]) {
                hunks.append(Hunk(before: left, after: right))
            }
        }
        // Git can treat a Unicode file with a byte-order mark as binary.
        // If the contents differ, an empty patch body does not mean a clean file.
        if hunks.isEmpty, !patch.isEmpty, !old.utf8.elementsEqual(new.utf8) {
            throw DesktopError("Git did not provide a text diff for this file.")
        }
        let after = PreviewSource(new, ext: file.ext, dark: dark)
        if hunks.isEmpty && old.isEmpty && !new.isEmpty && scope == .unstaged {
            hunks = [Hunk(before: 0..<0, after: 0..<after.lineCount)]
        }
        return Self(before: PreviewSource(old, ext: file.ext, dark: dark), after: after, hunks: hunks)
    }
}
