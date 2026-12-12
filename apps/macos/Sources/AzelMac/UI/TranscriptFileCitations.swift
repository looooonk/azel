import Foundation
import Markdown

/// Convert Codex file references to ordinary links only where Markdown allows prose.
enum TranscriptFileCitations {
    private static let directive = #/:{1,2}codex-file-citation\{((?:[^{}"'\r\n]|"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*')*)\}/#
    private static let attribute = #/^[ \t]*([\w-]+)[ \t]*=[ \t]*(?:"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|([^\s{}'"]+))/#

    static func markdown(_ source: String, cwd: String) -> String {
        guard source.containsBytes(":codex-file-citation{") else { return source }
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
