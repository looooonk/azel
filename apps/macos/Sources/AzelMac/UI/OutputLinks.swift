import Foundation
import Markdown

/// Only linked documents get output cards. Reference definitions, including
/// shortcut links like [Report], can appear later in a streaming reply.
struct OutputLinks: Equatable {
    let text: String
    let cwd: String

    var mayHaveLinks: Bool {
        text.containsBytes("](") || text.containsBytes("]:") || text.containsBytes("docs.google.com/") ||
            (text.containsBytes("<") && text.containsBytes(":"))
    }

    func collect() -> [TranscriptAsset] {
        guard !Task.isCancelled else { return [] }
        var collector = Collector(cwd: cwd)
        collector.visit(Document(parsing: text))
        return collector.assets
    }

    private struct Collector: MarkupWalker {
        let cwd: String
        var assets: [TranscriptAsset] = []
        var seen = Set<String>()

        mutating func defaultVisit(_ markup: any Markup) {
            if !Task.isCancelled { descendInto(markup) }
        }

        mutating func visitImage(_ image: Markdown.Image) {}

        mutating func visitLink(_ link: Markdown.Link) {
            guard let raw = link.destination, let url = TranscriptAsset(address: raw).destination(cwd: cwd),
                  TranscriptAsset.isOutputDocument(url), seen.insert(url.absoluteString).inserted else { return }
            assets.append(TranscriptAsset(address: raw, title: url.isFileURL ? "" : link.plainText))
        }
    }
}
