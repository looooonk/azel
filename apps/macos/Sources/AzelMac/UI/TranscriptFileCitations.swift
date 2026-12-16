import Foundation
import Markdown

/// Convert Codex file references to ordinary links only where Markdown allows prose.
enum TranscriptFileCitations {
    private static let marker: StaticString = ":codex-file-citation{"
    private static let directive = #/:{1,2}codex-file-citation\{((?:[^{}"'\r\n]|"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*')*)\}/#
    private static let attribute = #/^[ \t]*([\w-]+)[ \t]*=[ \t]*(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|([^\s{}'"]+))/#

    private static let completed: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.totalCostLimit = 1 << 20
        cache.countLimit = 256
        return cache
    }()

    static func markdown(_ source: String, cwd: String) -> String {
        guard source.containsBytes(marker) else { return source }
        let text = source.nativeUTF8
        let parts = TranscriptSegments.split(text)
        guard parts.count > 1 else { return growingPart(text, cwd: cwd) }

        // Only reuse complete blocks that parse independently. Keep the
        // original blank lines, including CRLF, between them. A later
        // reference definition can invalidate a previous split.
        var result = ""
        var start = text.startIndex
        for part in parts {
            result += text[start..<part.startIndex]
            let raw = String(part)
            if !raw.containsBytes(marker) {
                result += raw
            } else if part.endIndex == text.endIndex {
                result += growingPart(raw, cwd: cwd)
            } else {
                result += completedPart(raw, cwd: cwd)
            }
            start = part.endIndex
        }
        return result
    }

    /// A short final run may already contain complete paragraphs of
    /// citations. Reuse them as one unit while the last paragraph grows.
    /// Let the Markdown splitter decide again after every edit, since a
    /// reference definition can change the meaning of earlier links.
    private static func growingPart(_ source: String, cwd: String) -> String {
        guard let tail = TranscriptSegments.split(source, minimumLength: 1).last,
              tail.startIndex != tail.base.startIndex else { return replace(in: source, cwd: cwd) }

        let prefix = String(tail.base[..<tail.startIndex])
        let last = String(tail)
        let before = prefix.containsBytes(marker) ? completedPart(prefix, cwd: cwd) : prefix
        return before + (last.containsBytes(marker) ? replace(in: last, cwd: cwd) : last)
    }

    private static func completedPart(_ source: String, cwd: String) -> String {
        // A path cannot contain a NUL. Identical relative references in
        // two workspaces must open in the correct one.
        let key = (cwd + "\0" + source) as NSString
        if let hit = completed.object(forKey: key) { return hit as String }
        let output = replace(in: source, cwd: cwd)
        completed.setObject(output as NSString, forKey: key, cost: key.length * 2 + output.utf8.count)
        return output
    }

    static func replace(in source: String, cwd: String) -> String {
        var matches: [(range: Range<String.Index>, token: String, link: String)] = []
        for match in source.matches(of: directive) {
            let prefix = source[..<match.range.lowerBound]
            guard prefix.last != ":", prefix.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2),
                  let link = link(attributes: match.1, cwd: cwd) else { continue }
            matches.append((match.range, "azelcitation" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), link))
        }
        guard !matches.isEmpty else { return source }

        // A path can itself contain backticks, emphasis or an autolink. Mask the
        // complete reference before asking CommonMark which tokens occur in prose.
        func replacing(_ replacement: (String, String) -> String?) -> String {
            var result = "", start = source.startIndex
            for match in matches {
                guard let value = replacement(match.token, match.link) else { continue }
                result += source[start..<match.range.lowerBound] + value
                start = match.range.upperBound
            }
            return result + source[start...]
        }
        let masked = replacing { token, _ in token }
        var walker = ProseTokens()
        walker.visit(Document(parsing: masked))
        return replacing { token, link in walker.tokens.contains(token) ? link : nil }
    }

    private struct ProseTokens: MarkupWalker {
        var tokens: Set<String> = []
        mutating func visitText(_ text: Markdown.Text) {
            for match in text.string.matches(of: #/azelcitation[0-9A-F]{32}/#) { tokens.insert(String(match.0)) }
        }
        mutating func visitLink(_ link: Markdown.Link) {}
        mutating func visitImage(_ image: Markdown.Image) {}
    }

    private static func link(attributes: Substring, cwd: String) -> String? {
        var remaining = attributes, values: [String: String] = [:]
        while let match = remaining.prefixMatch(of: attribute) {
            let key = String(match.1)
            if let quoted = match.2 { values[key] = quoted.replacingOccurrences(of: #"\""#, with: "\"") }
            else if let quoted = match.3 { values[key] = quoted.replacingOccurrences(of: #"\'"#, with: "'") }
            else if let bare = match.4 { values[key] = String(bare) }
            remaining = remaining[match.range.upperBound...]
        }
        guard remaining.allSatisfy(\.isWhitespace), let path = values["path"], !path.isEmpty else { return nil }
        let url: URL
        if URL(string: path)?.scheme != nil {
            guard let address = TranscriptAsset.linkURL(path, cwd: cwd), let scheme = address.scheme?.lowercased() else { return nil }
            guard address.isFileURL || (["http", "https"].contains(scheme) && address.host != nil) else { return nil }
            url = address
        } else {
            let base = URL(fileURLWithPath: cwd, isDirectory: true)
            url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: base).absoluteURL
        }
        let filename = url.lastPathComponent
        let defaultLabel = (url.isFileURL || !url.pathExtension.isEmpty) && !filename.isEmpty ? filename : TranscriptAsset.webLabel(url)
        let name = [values["title"], values["label"]].compactMap { $0 }.first { !$0.isEmpty } ?? defaultLabel
        let label = name.map { character in
            character.isASCII && character.isPunctuation ? "\\" + String(character) : String(character)
        }.joined()
        let destination = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
        return "[\(label)](<\(destination)>)"
    }
}
