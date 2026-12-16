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

    /// One scanner per visible reply. A growing tail cannot affect earlier
    /// independent blocks. A reference definition, a fence spanning the
    /// boundary or a rewrite can, so ask the same splitter as the transcript
    /// for a safe boundary on every edit.
    actor Scanner {
        private var prefix: Substring?
        private var links: Collector?

        func collect(_ request: OutputLinks) -> [TranscriptAsset] {
            guard !Task.isCancelled else { return [] }
            guard request.text.utf8.count <= 256 * 1024,
                  let tail = TranscriptSegments.split(request.text, syntax: .commonMark).last, tail.startIndex != tail.base.startIndex else {
                prefix = nil
                links = nil
                return request.collect()
            }
            let head = tail.base[..<tail.startIndex]
            var collector: Collector
            if let prefix, let links, links.cwd == request.cwd, prefix.hasSameUTF8(as: head) {
                collector = links
            } else {
                collector = Collector(cwd: request.cwd)
                collector.visit(Document(parsing: String(head)))
                guard !Task.isCancelled else { return [] }
                prefix = head
                links = collector
            }
            collector.visit(Document(parsing: String(tail)))
            return collector.assets
        }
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
