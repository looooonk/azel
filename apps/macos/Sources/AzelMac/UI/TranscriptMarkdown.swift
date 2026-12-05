import AppKit
import MarkdownView
import SwiftUI

struct TranscriptMarkdown: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.colorScheme) private var scheme
    let text: String
    let cwd: String
    @State private var images: TranscriptImages?

    var body: some View {
        let bodyColor: Color = scheme == .dark ? Color(.sRGB, white: 196.0 / 255) : .primary
        MarkdownView((images?.source ?? text).trimmingCharacters(in: .newlines))
            .markdownBaseURL(URL(fileURLWithPath: cwd, isDirectory: true))
            .markdownFontGroup(TranscriptFonts(face: prefs.conversationTypeface, size: prefs.textSize))
            .markdownMathRenderingEnabled()
            .markdownLinksUnderlined()
            .markdownTableStyle(.github)
            .padding(.vertical, 0, for: .h1, .h2, .h3, .h4, .h5, .h6)
            .markdownCodeBlockStyle(TranscriptCodeStyle(size: prefs.textSize, face: prefs.conversationTypeface))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: images?.assets ?? [], cwd: cwd), urlScheme: "file"))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: images?.assets ?? [], cwd: cwd), urlScheme: "https"))
            .markdownElementRenderer(.image(TranscriptInlineImage(assets: images?.assets ?? [], cwd: cwd), urlScheme: "http"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "http"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "https"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "file"))
            .markdownElementRenderer(.link(TranscriptLink(), urlScheme: "mailto"))
            .tint(bodyColor, for: .inlineCodeBlock)
            .foregroundStyle(bodyColor)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .task(id: text) {
                guard text.contains("![") else { images = nil; return }
                let parsed = await Task.detached(priority: .utility) { TranscriptImages(source: text, cwd: cwd) }.value
                if !Task.isCancelled { images = parsed }
            }
    }
}

private struct TranscriptFonts: MarkdownFontGroup {
    let face: ConversationTypeface
    let size: CGFloat

    private func heading(_ scale: CGFloat) -> NSFont {
        NSFontManager.shared.convert(face.appKitFont(size: size * scale), toHaveTrait: .boldFontMask)
    }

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
    let face: ConversationTypeface

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(configuration.language ?? "Code").font(DesktopFont.caption).foregroundStyle(.secondary)
                Spacer()
                SymbolButton(title: "Copy code", symbol: "doc.on.doc", side: 21) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(configuration.code, forType: .string)
                }
            }
            Text(verbatim: configuration.code).font(face.font(size: max(11, size - 2)))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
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
                    .foregroundStyle(.blue)
                    .underline(hovering)
                    .background(hovering ? Color.blue.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 3))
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
        return accessibilityHint(text).azelHoverPanel(edge: .above) {
            Text(verbatim: text).font(DesktopFont.font(size: 11)).lineLimit(4)
                .padding(.horizontal, 9).padding(.vertical, 6).frame(maxWidth: 320)
                .fixedSize(horizontal: false, vertical: true)
                .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
        }
    }
}
