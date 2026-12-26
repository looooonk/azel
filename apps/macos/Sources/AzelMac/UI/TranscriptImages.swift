import Markdown
import MarkdownView
import SwiftUI

/// MarkdownView dispatches custom image renderers by URL scheme. Resolve relative image
/// references using the parser's source ranges, which leave code fences and examples alone.
struct TranscriptMarkup: MarkupWalker {
    let cwd: String
    let preserveLineBreaks: Bool
    private(set) var assets: [TranscriptAsset] = []
    private(set) var equations: [String: String] = [:]
    private let byteOffset: Int
    private var checkEquations = false
    private var equationPrefix = "azel-math-"
    private var edits: [(Range<Int>, String)] = []
    private var starts = [0]
    private var escapedBreaks: Set<Int> = []
    private var originalImages: ArraySlice<Markdown.Image>?
    private var imageIDs = Set<String>()
    private var original: [UInt8] = []
    private(set) var source: String

    init(source: String, cwd: String, preserveLineBreaks: Bool = false, byteOffset: Int = 0) {
        self.byteOffset = byteOffset
        self.source = source
        self.cwd = cwd
        self.preserveLineBreaks = preserveLineBreaks
        guard Self.needsParsing(source, preserveLineBreaks: preserveLineBreaks) else { return }
        checkEquations = source.containsBytes("$$") || source.containsBytes("\\[")
        if checkEquations && source.containsBytes("azel-math-") {
            // A literal code fence must never alias an equation.
            equationPrefix += UUID().uuidString + "-"
        }
        original = Array(source.utf8)
        for (index, byte) in original.enumerated() {
            if byte == 10 || (byte == 13 && (index + 1 == original.count || original[index + 1] != 10)) {
                starts.append(index + 1)
            }
        }
        visit(Document(parsing: sourceForRanges()))
        if !edits.isEmpty {
            // A paste can add thousands of hard breaks. Replacing them in
            // place repeatedly copies the entire suffix after each edit.
            var result: [UInt8] = []
            result.reserveCapacity(original.count + 2 * edits.count)
            var offset = 0
            for (bounds, replacement) in edits {
                guard bounds.lowerBound >= offset else { continue }
                result.append(contentsOf: original[offset..<bounds.lowerBound])
                result.append(contentsOf: replacement.utf8)
                offset = bounds.upperBound
            }
            result.append(contentsOf: original[offset...])
            self.source = String(decoding: result, as: UTF8.self)
        }
        original = []; edits = []; starts = []; escapedBreaks = []
        originalImages = nil
        imageIDs = []
    }

    /// CommonMark consumes backslash-newline without advancing inline source
    /// coordinates. Mask the slash only for the range pass. The original hard
    /// break stays in the Markdown that the reader actually renders.
    private mutating func sourceForRanges() -> String {
        guard source.containsBytes("\\\n") || source.containsBytes("\\\r") else { return source }
        var masked = original
        for line in starts.indices.dropFirst() {
            let end = lineEnd(line)
            var start = end
            while start > 0 && original[start - 1] == 92 { start -= 1 }
            if !(end - start).isMultiple(of: 2) {
                // A blank could turn a literal fence followed by a slash
                // into a closing fence and expose examples inside it.
                masked[end - 1] = UInt8(ascii: "x")
                escapedBreaks.insert(line)
            }
        }
        guard !escapedBreaks.isEmpty else { return source }
        if source.containsBytes("![") {
            // Use the original metadata for multiline labels and references.
            var collector = ImageCollector()
            collector.visit(Document(parsing: source))
            originalImages = collector.images[...]
        }
        return String(decoding: masked, as: UTF8.self)
    }

    private struct ImageCollector: MarkupWalker {
        var images: [Markdown.Image] = []
        mutating func visitImage(_ image: Markdown.Image) { images.append(image) }
    }

    private func lineEnd(_ line: Int) -> Int {
        let end = starts[line] - 1
        if end > 0 && original[end] == 10 && original[end - 1] == 13 { return end - 1 }
        return end
    }

    private final class Cached {
        let markup: TranscriptMarkup
        init(_ markup: TranscriptMarkup) { self.markup = markup }
    }

    private struct Request: Hashable {
        let text: String
        let cwd: String
        let preserveLineBreaks: Bool
        let rendersFileCitations: Bool
    }

    /// Hashes the whole request. An array key hashes by its count alone, so every entry shared one bucket
    /// and each lookup compared against the whole cache.
    private final class Key: NSObject {
        let request: Request
        private let fingerprint: Int

        init(_ request: Request) {
            self.request = request
            fingerprint = request.hashValue
        }
        override var hash: Int { fingerprint }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Key else { return false }
            return request.cwd == other.request.cwd && request.preserveLineBreaks == other.request.preserveLineBreaks
                && request.rendersFileCitations == other.request.rendersFileCitations
                && request.text.hasSameUTF8(as: other.request.text)
        }
    }

    private static let cache: NSCache<Key, Cached> = {
        let cache = NSCache<Key, Cached>()
        cache.totalCostLimit = 4 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()

    static func cached(_ text: String, cwd: String, preserveLineBreaks: Bool, rendersFileCitations: Bool) -> Self {
        let request = Request(text: text, cwd: cwd, preserveLineBreaks: preserveLineBreaks,
                              rendersFileCitations: rendersFileCitations)
        return cached(request) {
            let source = rendersFileCitations ? TranscriptFileCitations.markdown(text, cwd: cwd) : text
            guard !preserveLineBreaks, source.utf8.count > TranscriptSegments.minimumLength,
                  source.utf8.count <= 256 * 1024, needsParsing(source), !source.containsBytes("azel-math-"),
                  let tail = TranscriptSegments.split(source, minimumLength: 440, syntax: .commonMark).last,
                  tail.startIndex != tail.base.startIndex else {
                return Self(source: source, cwd: cwd, preserveLineBreaks: preserveLineBreaks)
            }

            // Reuse the range walk for complete paragraphs. Keep the exact
            // intervening newlines and the original source offsets in the
            // equation keys, then let MarkdownView parse the assembled text.
            let head = String(tail.base[..<tail.startIndex])
            let prefix = Request(text: head, cwd: cwd, preserveLineBreaks: false, rendersFileCitations: false)
            var result = cached(prefix) { Self(source: head, cwd: cwd) }
            let end = Self(source: String(tail), cwd: cwd, byteOffset: head.utf8.count)
            result.source += end.source
            result.equations.merge(end.equations) { _, latest in latest }
            if !end.assets.isEmpty {
                var ids = Set(result.assets.map(\.id))
                result.assets += end.assets.filter { ids.insert($0.id).inserted }
            }
            return result
        }
    }

    private static func cached(_ request: Request, create: () -> Self) -> Self {
        let key = Key(request)
        if let hit = cache.object(forKey: key) { return hit.markup }
        let parsed = create()
        cache.setObject(Cached(parsed), forKey: key, cost: request.text.utf8.count)
        return parsed
    }

    static func needsParsing(_ text: String, preserveLineBreaks: Bool = false) -> Bool {
        text.containsBytes("![") || text.containsBytes("$$") || text.containsBytes("\\[")
            || (preserveLineBreaks && (text.containsBytes("\n") || text.containsBytes("\r")))
    }

    mutating func defaultVisit(_ markup: any Markup) {
        guard preserveLineBreaks else { descendInto(markup); return }
        // Keep the preceding sibling as we traverse. Accessing child(at:)
        // separately for each soft break counts every earlier sibling again.
        var previous: (any Markup)?
        for child in markup.children {
            if child is SoftBreak {
                if let line = previous?.range?.upperBound.line, line > 0, starts.indices.contains(line),
                   !escapedBreaks.contains(line) {
                    let end = lineEnd(line)
                    edits.append((end..<end, "  "))
                }
            } else {
                visit(child)
            }
            previous = child
        }
    }

    private func offsets(_ range: SourceRange) -> Range<Int>? {
        guard starts.indices.contains(range.lowerBound.line - 1), starts.indices.contains(range.upperBound.line - 1) else { return nil }
        let start = starts[range.lowerBound.line - 1] + range.lowerBound.column - 1
        let end = starts[range.upperBound.line - 1] + range.upperBound.column - 1
        return start >= 0 && end <= original.count && start <= end ? start..<end : nil
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
        guard checkEquations, let range = paragraph.range, let bounds = offsets(range) else { defaultVisit(paragraph); return }
        if paragraph.parent is BlockQuote, range.lowerBound.line != range.upperBound.line {
            defaultVisit(paragraph)
            return
        }
        let raw = String(decoding: original[bounds], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let close = raw.hasPrefix("$$") ? "$$" : raw.hasPrefix("\\[") ? "\\]" : ""
        guard !close.isEmpty, raw.hasSuffix(close), raw.count > 4 else { defaultVisit(paragraph); return }
        let body = raw.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains(close), !body.isEmpty else { defaultVisit(paragraph); return }
        if originalImages != nil, raw.containsBytes("![") {
            // The metadata walk also saw any image syntax inside this
            // display equation. Keep the two walks in step.
            var collector = ImageCollector()
            collector.visit(paragraph)
            originalImages = originalImages?.dropFirst(collector.images.count)
        }
        // A fenced placeholder preserves enclosing Markdown and reference definitions.
        // Appending to the answer must not invalidate every earlier block.
        // The renderer reads the equation's current value from the style.
        insertEquation(body, at: bounds)
    }

    // A quote can contain prose followed by a display in the same paragraph.
    // Its repeated Markdown markers must stay outside the formula and the
    // closing fence must remain within the quote.
    mutating func visitText(_ text: Markdown.Text) {
        guard checkEquations, text.parent?.parent is BlockQuote,
              let range = text.range, let paragraph = text.parent?.range,
              range.lowerBound.line < paragraph.upperBound.line, paragraph.upperBound.line <= starts.count,
              let bounds = offsets(range) else { return }
        guard text.string.hasPrefix("[") || text.string.hasPrefix("$$") else { return }
        let start = starts[range.lowerBound.line - 1]
        let firstEnd = lineEnd(range.lowerBound.line)
        guard (start...firstEnd).contains(bounds.lowerBound) else { return }
        let prefix = String(decoding: original[start..<bounds.lowerBound], as: UTF8.self)
        guard prefix.contains(">"), prefix.allSatisfy({ $0 == ">" || $0.isWhitespace }) else { return }
        let opener = String(decoding: original[bounds.lowerBound..<firstEnd], as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        guard opener == #"\["# || opener == "$$" else { return }
        let close = opener == "$$" ? "$$" : #"\]"#
        var lines: [String] = []
        for line in range.lowerBound.line..<paragraph.upperBound.line {
            let end = line + 1 < starts.count ? lineEnd(line + 1) : original.count
            let raw = String(decoding: original[starts[line]..<end], as: UTF8.self)
            guard raw.hasPrefix(prefix) else { return }
            let content = raw.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if content == close {
                if !lines.isEmpty {
                    insertEquation(lines.joined(separator: "\n"), at: bounds.lowerBound..<end, prefix: prefix)
                }
                return
            }
            lines.append(content)
        }
    }

    private mutating func insertEquation(_ body: String, at bounds: Range<Int>, prefix: String = "\n") {
        let key = equationPrefix + String(byteOffset + bounds.lowerBound)
        equations[key] = body
        edits.append((bounds, "```" + key + "\n" + prefix + "```"))
    }

    mutating func visitImage(_ node: Markdown.Image) {
        let image = originalImages == nil ? node : originalImages?.popFirst()
        guard let image, let address = image.source, address == node.source,
              let range = node.range, let bounds = offsets(range),
              original[bounds].starts(with: "![".utf8),
              let url = TranscriptAsset(address: address).destination(cwd: cwd) else { return }
        let asset = TranscriptAsset(address: url.absoluteString, title: image.plainText, mime: "image/unknown")
        if imageIDs.insert(asset.id).inserted { assets.append(asset) }
        let alt = asset.title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "]", with: "\\]")
        edits.append((bounds, "![\(alt)](<\(url.absoluteString)>)"))
    }
}

struct TranscriptInlineImage: MarkdownImageRenderer {
    let assets: [TranscriptAsset]
    let cwd: String

    typealias Configuration = MarkdownImageRendererConfiguration
    typealias Body = AnyView

    func makeBody(configuration: MarkdownImageRendererConfiguration) -> AnyView {
        AnyView(InlineImage(asset: TranscriptAsset(address: configuration.url.absoluteString,
                                           title: configuration.alternativeText ?? "", mime: "image/unknown"),
                    assets: assets, cwd: cwd))
    }

    private struct InlineImage: View {
        @Environment(\.openTranscriptImages) private var open
        let asset: TranscriptAsset
        let assets: [TranscriptAsset]
        let cwd: String
        var body: some View {
            Button {
                let index = assets.firstIndex { $0.id == asset.id }
                open?(TranscriptImageGroup(assets: index == nil ? [asset] : assets, cwd: cwd, index: index ?? 0))
            } label: {
                AssetImage(asset: asset, cwd: cwd, pixels: 1200)
                    .frame(maxWidth: 600, maxHeight: 280)
            }.buttonStyle(.plain).linkPointer().accessibilityLabel(asset.title.isEmpty ? "Open image" : asset.title)
        }
    }
}
