import Markdown
import MarkdownView
import SwiftUI

/// MarkdownView dispatches custom image renderers by URL scheme. Resolve relative image
/// references using the parser's source ranges, which leave code fences and examples alone.
struct TranscriptImages: MarkupWalker {
    let cwd: String
    private(set) var assets: [TranscriptAsset] = []
    private var edits: [(SourceRange, String)] = []
    private(set) var source: String

    init(source: String, cwd: String) {
        self.source = source
        self.cwd = cwd
        guard source.contains("![") else { return }
        visit(Document(parsing: source))
        let original = Array(source.utf8)
        var starts = [0]
        for (index, byte) in original.enumerated() where byte == 10 { starts.append(index + 1) }
        var result = original
        for (range, replacement) in edits.reversed() {
            guard starts.indices.contains(range.lowerBound.line - 1), starts.indices.contains(range.upperBound.line - 1) else { continue }
            let start = starts[range.lowerBound.line - 1] + range.lowerBound.column - 1
            let end = starts[range.upperBound.line - 1] + range.upperBound.column - 1
            if start >= 0, end <= original.count, start <= end {
                result.replaceSubrange(start..<end, with: replacement.utf8)
            }
        }
        self.source = String(decoding: result, as: UTF8.self)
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

    func makeBody(configuration: Configuration) -> some View {
        InlineImage(asset: TranscriptAsset(address: configuration.url.absoluteString,
                                           title: configuration.alternativeText ?? "", mime: "image/unknown"),
                    assets: assets, cwd: cwd)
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
