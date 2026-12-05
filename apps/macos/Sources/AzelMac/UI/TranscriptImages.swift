import Markdown
import MarkdownView
import SwiftUI

/// MarkdownView dispatches custom image renderers by URL scheme. Resolve relative image
/// references using the parser's source ranges, which leave code fences and examples alone.
struct TranscriptMarkup: MarkupWalker {
    let cwd: String
    private(set) var assets: [TranscriptAsset] = []
    private(set) var equations: [String: String] = [:]
    private var edits: [(SourceRange, String)] = []
    private var starts = [0]
    private var original: [UInt8] = []
    private(set) var source: String

    init(source: String, cwd: String) {
        self.source = source
        self.cwd = cwd
        guard Self.needsParsing(source) else { return }
        original = Array(source.utf8)
        for (index, byte) in original.enumerated() where byte == 10 { starts.append(index + 1) }
        visit(Document(parsing: source))
        var result = original
        for (range, replacement) in edits.reversed() {
            if let bounds = offsets(range) { result.replaceSubrange(bounds, with: replacement.utf8) }
        }
        self.source = String(decoding: result, as: UTF8.self)
        original = []; edits = []; starts = []
    }

    static func needsParsing(_ text: String) -> Bool { text.contains("![") || text.contains("$$") || text.contains("\\[") }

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
        edits.append((range, "```" + key + "\n\n```"))
    }

    mutating func visitImage(_ image: Markdown.Image) {
        guard let address = image.source, let range = image.range,
              let url = TranscriptAsset(address: address).destination(cwd: cwd) else { return }
        let asset = TranscriptAsset(address: url.absoluteString, title: image.plainText, mime: "image/unknown")
        if !assets.contains(where: { $0.id == asset.id }) { assets.append(asset) }
        let alt = image.plainText.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "]", with: "\\]")
        edits.append((range, "![\(alt)](<\(url.absoluteString)>)"))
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
