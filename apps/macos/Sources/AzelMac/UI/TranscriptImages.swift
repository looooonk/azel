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
    private var edits: [(Range<Int>, String)] = []
    private var starts = [0]
    private var original: [UInt8] = []
    private(set) var source: String

    init(source: String, cwd: String, preserveLineBreaks: Bool = false) {
        self.source = source
        self.cwd = cwd
        self.preserveLineBreaks = preserveLineBreaks
        guard Self.needsParsing(source, preserveLineBreaks: preserveLineBreaks) else { return }
        original = Array(source.utf8)
        for (index, byte) in original.enumerated() where byte == 10 { starts.append(index + 1) }
        visit(Document(parsing: source))
        var result = original
        for (bounds, replacement) in edits.reversed() {
            result.replaceSubrange(bounds, with: replacement.utf8)
        }
        self.source = String(decoding: result, as: UTF8.self)
        original = []; edits = []; starts = []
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
        init(_ request: Request) { self.request = request }
        override var hash: Int { request.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Key)?.request == request }
    }

    private static let cache: NSCache<Key, Cached> = {
        let cache = NSCache<Key, Cached>()
        cache.totalCostLimit = 4 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()

    static func cached(_ text: String, cwd: String, preserveLineBreaks: Bool, rendersFileCitations: Bool) -> Self {
        let key = Key(Request(text: text, cwd: cwd, preserveLineBreaks: preserveLineBreaks,
                              rendersFileCitations: rendersFileCitations))
        if let hit = cache.object(forKey: key) { return hit.markup }
        let source = rendersFileCitations ? TranscriptFileCitations.markdown(text, cwd: cwd) : text
        let parsed = Self(source: source, cwd: cwd, preserveLineBreaks: preserveLineBreaks)
        cache.setObject(Cached(parsed), forKey: key, cost: text.utf8.count)
        return parsed
    }

    static func needsParsing(_ text: String, preserveLineBreaks: Bool = false) -> Bool {
        text.containsBytes("![") || text.containsBytes("$$") || text.containsBytes("\\[") || (preserveLineBreaks && text.utf8.contains(10))
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        // Only soft breaks inside prose need a Markdown hard break. Fences, tables,
        // blank lines and existing hard breaks are separate nodes in the syntax tree.
        guard preserveLineBreaks, softBreak.indexInParent > 0,
              let previous = softBreak.parent?.child(at: softBreak.indexInParent - 1),
              let line = previous.range?.upperBound.line, starts.indices.contains(line) else { return }
        var end = starts[line] - 1
        if end > 0 && original[end - 1] == 13 { end -= 1 }
        edits.append((end..<end, "  "))
    }

    private func offsets(_ range: SourceRange) -> Range<Int>? {
        guard starts.indices.contains(range.lowerBound.line - 1), starts.indices.contains(range.upperBound.line - 1) else { return nil }
        let start = starts[range.lowerBound.line - 1] + range.lowerBound.column - 1
        let end = starts[range.upperBound.line - 1] + range.upperBound.column - 1
        return start >= 0 && end <= original.count && start <= end ? start..<end : nil
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
        guard let range = paragraph.range, let bounds = offsets(range) else { descendInto(paragraph); return }
        let raw = String(decoding: original[bounds], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let close = raw.hasPrefix("$$") ? "$$" : raw.hasPrefix("\\[") ? "\\]" : ""
        guard !close.isEmpty, raw.hasSuffix(close), raw.count > 4 else { descendInto(paragraph); return }
        let body = raw.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.contains(close), !body.isEmpty else { descendInto(paragraph); return }
        // A fenced placeholder preserves enclosing Markdown and reference definitions.
        let key = "azel-math-" + UUID().uuidString.lowercased()
        equations[key] = body
        edits.append((bounds, "```" + key + "\n\n```"))
    }

    mutating func visitImage(_ image: Markdown.Image) {
        guard let address = image.source, let range = image.range, let bounds = offsets(range),
              let url = TranscriptAsset(address: address).destination(cwd: cwd) else { return }
        let asset = TranscriptAsset(address: url.absoluteString, title: image.plainText, mime: "image/unknown")
        if !assets.contains(where: { $0.id == asset.id }) { assets.append(asset) }
        let alt = image.plainText.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "]", with: "\\]")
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
            }.buttonStyle(.plain).accessibilityLabel(asset.title.isEmpty ? "Open image" : asset.title)
        }
    }
}
