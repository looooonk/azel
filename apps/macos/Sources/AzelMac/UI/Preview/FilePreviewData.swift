import AppKit
import Highlightr
import UniformTypeIdentifiers

struct PreviewSource {
    var text: String
    var lines: [AttributedString]

    init(_ text: String, ext: String, dark: Bool) {
        self.text = text
        let languages = ["swift": "swift", "py": "python", "rs": "rust", "js": "javascript",
                         "jsx": "javascript", "ts": "typescript", "tsx": "typescript", "sh": "bash",
                         "zsh": "bash", "md": "markdown", "tex": "latex", "yml": "yaml", "h": "c", "m": "objectivec"]
        let range = NSRange(location: 0, length: (text as NSString).length)
        if text.utf8.count < 300_000, let engine = Highlightr(),
           engine.setTheme(to: dark ? "atom-one-dark" : "xcode"),
           let richText = engine.highlight(text, as: languages[ext] ?? ext), richText.string == text {
            let styled = NSMutableAttributedString(attributedString: richText)
            styled.removeAttribute(.font, range: range)
            styled.removeAttribute(.backgroundColor, range: range)
            let string = text as NSString
            var rendered: [AttributedString] = []
            var position = 0
            while position < string.length {
                let line = string.lineRange(for: NSRange(location: position, length: 0))
                var end = NSMaxRange(line)
                while end > position, [10, 13].contains(string.character(at: end - 1)) { end -= 1 }
                let body = styled.attributedSubstring(from: NSRange(location: position, length: end - position))
                rendered.append(AttributedString(body))
                position = NSMaxRange(line)
            }
            if text.isEmpty || text.last?.isNewline == true { rendered.append(AttributedString()) }
            self.lines = rendered
        } else {
            self.lines = text.components(separatedBy: "\n").map { AttributedString($0) }
        }
    }

    func lineText(at index: Int?) -> String? {
        guard let index, lines.indices.contains(index) else { return nil }
        return String(lines[index].characters)
    }

    static func read(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 4_000_000
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw DesktopError("This file is too large for the text preview.") }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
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
        _ = try WorkspaceChanges.git(directory, ["rev-parse", "--show-toplevel"])
        func revision(_ ref: String) throws -> String {
            let spec = ref + ":./" + name
            // A newly added or removed file has an empty side.
            guard (try? WorkspaceChanges.git(directory, ["cat-file", "-e", spec])) != nil else { return "" }
            return try WorkspaceChanges.git(directory, ["show", spec])
        }
        let old = try revision(scope == .staged ? "HEAD" : "")
        let new = try scope == .staged ? revision("") : (FileManager.default.fileExists(atPath: file.url.path) ? PreviewSource.read(file.url) : "")
        let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--unified=0"]
        let patch = try WorkspaceChanges.git(directory, args + (scope == .staged ? ["--cached"] : []) + ["--", name])
        var hunks: [Hunk] = []
        for line in patch.split(separator: "\n") where line.hasPrefix("@@ ") {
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
        if hunks.isEmpty && old.isEmpty && !new.isEmpty && scope == .unstaged {
            hunks = [Hunk(before: 0..<0, after: 0..<new.lineCount)]
        }
        return Self(before: PreviewSource(old, ext: file.ext, dark: dark), after: PreviewSource(new, ext: file.ext, dark: dark), hunks: hunks)
    }

    func rows(split: Bool) -> [Row] {
        var result: [Row] = [], left = 0, right = 0
        func append(_ before: Int?, _ after: Int?, _ kind: Row.Kind) {
            result.append(Row(id: result.count, before: before, after: after, kind: kind))
        }
        for hunk in hunks {
            while left < hunk.before.lowerBound && right < hunk.after.lowerBound {
                append(left, right, .context); left += 1; right += 1
            }
            if split {
                for offset in 0..<max(hunk.before.count, hunk.after.count) {
                    append(offset < hunk.before.count ? left + offset : nil,
                           offset < hunk.after.count ? right + offset : nil, .added)
                }
            } else {
                for number in hunk.before { append(number, nil, .removed) }
                for number in hunk.after { append(nil, number, .added) }
            }
            left = hunk.before.upperBound
            right = hunk.after.upperBound
        }
        let count = after.text.lineCount
        while right < count {
            append(left < before.lines.count ? left : nil, right, .context)
            left += 1; right += 1
        }
        return result
    }
}


private extension String {
    var lineCount: Int {
        guard !isEmpty else { return 0 }
        return utf8.reduce(last?.isNewline == true ? 0 : 1) { $0 + ($1 == 10 ? 1 : 0) }
    }
}
