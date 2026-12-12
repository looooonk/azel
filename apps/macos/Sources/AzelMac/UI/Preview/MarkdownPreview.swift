import SwiftUI

struct MarkdownPreview: View {
    let text: String
    let cwd: String
    @Environment(DesktopPreferences.self) private var prefs
    @State private var window = TranscriptWindow(opensAtTop: true)

    var body: some View {
        GeometryReader { viewport in document(size: viewport.size) }
    }

    private func document(size: CGSize) -> some View {
        window.viewportHeight = size.height
        let layout = TranscriptWindow.Layout(width: min(820, size.width - 32),
                                              textSize: prefs.textSize, typeface: prefs.conversationTypeface,
                                              expandedTools: false)
        return ScrollView {
            TranscriptMarkdown(text: text, cwd: cwd)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .environment(\.transcriptWindow, window)
                .environment(\.markdownLayout, layout)
                .environment(\.transcriptMessageID, "preview")
                .backgroundPreferenceValue(TranscriptReadingAnchors.self) { anchors in
                    GeometryReader { geometry in
                        MarkdownPreviewPosition(window: window, width: geometry.size.width,
                                                frames: TranscriptReadingAnchors.frames(anchors, in: geometry))
                    }
                }
        }
    }
}
