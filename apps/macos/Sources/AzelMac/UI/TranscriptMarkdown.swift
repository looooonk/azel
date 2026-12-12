import AppKit
import Markdown
import MarkdownView
import SwiftUI

struct TranscriptMarkdown: View {
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.transcriptMessageID) private var messageID
    @StateObject private var selections = Selection()

    /// The same view can host a different message after scrolling. Keep
    /// selection while the text streams, then start with a clean group.
    @MainActor private final class Selection: ObservableObject {
        private var message: String?
        private var current: DocumentSelection?

        func group(for id: String?) -> DocumentSelection {
            if message == id, let current { return current }
            message = id
            let selection = DocumentSelection()
            current = selection
            return selection
        }
    }

    let text: String
    let cwd: String
    var preserveLineBreaks = false
    var rendersFileCitations = false
    var collapsedRequest = false
    static let requestHeight: CGFloat = 220

    var body: some View {
        let markup = TranscriptMarkup.cached(text, cwd: cwd, preserveLineBreaks: preserveLineBreaks, rendersFileCitations: rendersFileCitations)
        let source = markup.source.trimmingCharacters(in: .newlines)
        let segments = TranscriptSegments.split(source)
        Group {
            if collapsedRequest && segments.count > 1 {
                RequestSegments(total: segments.count) { count in
                    blocks(segments, count: count)
                }.id(messageID)
            } else {
                blocks(segments, count: segments.count)
            }
        }
            .markdownBaseURL(URL(fileURLWithPath: cwd, isDirectory: true))
            .markdownFontGroup(TranscriptFonts(face: prefs.conversationTypeface, size: prefs.textSize))
            .markdownMathRenderingEnabled()
            .markdownLinksUnderlined()
            .padding(.vertical, 0, for: .h1, .h2, .h3, .h4, .h5, .h6)
            .markdownCodeBlockStyle(TranscriptCodeStyle(size: prefs.textSize, equations: markup.equations))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: markup.assets, cwd: cwd), urlScheme: "file"))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: markup.assets, cwd: cwd), urlScheme: "https"))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: markup.assets, cwd: cwd), urlScheme: "http"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "http"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "https"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "file"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "mailto"))
            .tint(PanelColor.ink, for: .inlineCodeBlock)
            .foregroundStyle(PanelColor.ink)
            .environment(\.documentSelection, selections.group(for: messageID))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func blocks(_ segments: [Substring], count: Int) -> some View {
        // Segments stack with the same spacing as the blocks inside them, so the split never shows.
        let spacing = TranscriptSegment.blockSpacing(prefs.textSize, preserveLineBreaks: preserveLineBreaks)
        if count >= 8 && !collapsedRequest {
            MarkdownWindow(count: count, groupSize: 1, spacing: spacing,
                           estimatedRowHeight: prefs.textSize * 40, fromStart: preserveLineBreaks) { range in
                segmentRows(segments, range: range)
            }
        } else {
            VStack(alignment: .leading, spacing: spacing) { segmentRows(segments, range: 0..<count) }
        }
    }

    private func segmentRows(_ segments: [Substring], range: Range<Int>) -> some View {
        ForEach(range, id: \.self) { index in
            TranscriptSegment(source: String(segments[index]), index: index, cwd: cwd,
                              preserveLineBreaks: preserveLineBreaks, collapsedRequest: collapsedRequest)
                .equatable()
        }
    }
}

/// A long prompt often fills the bubble with its first Markdown segment.
/// A segment can also have very little visible text, e.g. a single long
/// link. In that case include more until the preview is full.
private struct RequestSegments<Content: View>: View {
    let total: Int
    let content: (Int) -> Content
    @State private var shown = 1

    var body: some View {
        let count = min(shown, total)
        content(count)
            .onGeometryChange(for: Int.self) { proxy in
                proxy.size.height <= TranscriptMarkdown.requestHeight && count < total ? count + 1 : 0
            } action: { next in
                if next > 0 { shown = next }
            }
    }
}

/// One separately parsed run of a message's top-level blocks. Unchanged runs skip both parsing and rendering
/// while a streamed reply grows.
private struct TranscriptSegment: View, Equatable {
    @Environment(DesktopPreferences.self) private var prefs
    let source: String
    let index: Int
    let cwd: String
    let preserveLineBreaks: Bool
    let collapsedRequest: Bool
    @State private var parser = SegmentParser()

    static func blockSpacing(_ textSize: CGFloat, preserveLineBreaks: Bool) -> CGFloat {
        textSize * (preserveLineBreaks ? 0.85 : 0.45)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index && lhs.cwd == rhs.cwd && lhs.preserveLineBreaks == rhs.preserveLineBreaks
            && lhs.collapsedRequest == rhs.collapsedRequest && lhs.source == rhs.source
    }

    var body: some View {
        let preprocess = SegmentParser.needsMath(source)
        MarkdownReader(preprocess ? source : "") { result in
            let document = parser.document(source, preprocessed: preprocess ? result.document : nil)
            TranscriptBlocks(result: result, node: document,
                             prose: TranscriptProse(cwd: cwd, size: prefs.textSize, math: result.mathContext,
                                                   blockSpacing: Self.blockSpacing(prefs.textSize, preserveLineBreaks: preserveLineBreaks),
                                                   collapsedRequest: collapsedRequest, fromStart: preserveLineBreaks),
                             segment: index)
                .font(prefs.conversationTypeface.font(size: prefs.textSize))
        }
        .selectionPart(index)
    }
}

/// The reader builds source ranges for incremental parsing by counting
/// from line 1 for each block. We only use its rendering environment and
/// math preprocessor. Without math, parse the same CommonMark tree once
/// and give the renderer each block directly, as in standardBlock.
private final class SegmentParser {
    private var cached: (source: String, document: Markdown.Document)?

    static func needsMath(_ text: String) -> Bool {
        text.containsBytes("$") || text.containsBytes("\\(") ||
            text.containsBytes("\\[") || text.containsBytes("\\begin{")
    }

    func document(_ source: String, preprocessed: Markdown.Document?) -> Markdown.Document {
        if let preprocessed {
            cached = nil
            return preprocessed
        }
        if let cached, cached.source == source { return cached.document }
        let document = Markdown.Document(parsing: source)
        cached = (source, document)
        return document
    }
}

private struct TranscriptFonts: MarkdownFontGroup {
    let face: ConversationTypeface
    let size: CGFloat

    private func heading(_ scale: CGFloat) -> NSFont { face.appKitFont(size: size * scale, bold: true) }

    var body: any CustomCTFontConvertible { face.appKitFont(size: size) }
    var blockQuote: any CustomCTFontConvertible { body }
    var tableBody: any CustomCTFontConvertible { body }
    var tableHeader: any CustomCTFontConvertible { heading(1) }
    var h1: any CustomCTFontConvertible { heading(1.55) }
    var h2: any CustomCTFontConvertible { heading(1.3) }
    var h3: any CustomCTFontConvertible { heading(1.15) }
    var h4: any CustomCTFontConvertible { heading(1.05) }
    var h5: any CustomCTFontConvertible { heading(1) }
    var h6: any CustomCTFontConvertible { heading(0.95) }
    var inlineMath: any CustomCTFontConvertible { body }
    var displayMath: any CustomCTFontConvertible { face.appKitFont(size: size * 1.1) }
}

private struct TranscriptCodeStyle: MarkdownCodeBlockStyle {
    let size: CGFloat
    let equations: [String: String]

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if let language = configuration.language, let equation = equations[language] {
            TranscriptEquation(equation: equation, size: size * 1.1)
        } else { code(configuration) }
    }

    private func code(_ configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(configuration.language ?? "Code").font(DesktopFont.caption).foregroundStyle(.secondary)
                Spacer()
                SymbolButton(title: "Copy code", symbol: "doc.on.doc", side: 21) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(configuration.code, forType: .string)
                }
            }
            SelectableCodeText(content: AttributedString(configuration.code), size: max(11, size - 2))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11).frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct TranscriptLink: MarkdownLinkRenderer {
    func makeBody(configuration: Configuration) -> some View {
        LinkLabel(configuration: configuration)
    }

    private struct LinkLabel: View {
        let configuration: MarkdownLinkRendererConfiguration
        @Environment(\.openTranscriptFile) private var openFile
        @Environment(\.openURL) private var openURL
        @State private var hovering = false
        var body: some View {
            let url = configuration.url.absoluteURL
            Button {
                if url.isFileURL { openFile(PreviewFile(url: url)) }
                else { openURL(url) }
            } label: {
                HStack(spacing: 2) {
                    if url.isFileURL { Image(systemName: "doc").font(.system(size: 11)) }
                    configuration.label
                }
                    .foregroundStyle(PanelColor.accent)
                    .underline(hovering)
                    .background(hovering ? PanelColor.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 3))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityAddTraits(.isLink)
            .transcriptLinkHint(url)
        }
    }
}

extension View {
    func transcriptLinkHint(_ url: URL) -> some View {
        let text = url.isFileURL ? url.path : url.absoluteString
        return accessibilityHint(text).azelTooltip(edge: .above) {
            Text(verbatim: text).font(.system(size: 13, design: .monospaced))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .fixedSize(horizontal: false, vertical: true)
                .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
        }
    }
}
