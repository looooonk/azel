import AppKit
import SwiftUI

struct SourceProviderIcon: View {
    let name: String
    var body: some View {
        switch name {
        case "ChatGPT App Tools": BrandMark.harness(.codex)
        case "Workspace": Image(systemName: "folder")
        case "Web search": Image(systemName: "globe")
        case "Cited links": InspectorMark.sources
        default: Image(systemName: "puzzlepiece.extension")
        }
    }
}

struct InspectorSources: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.openTranscriptFile) private var openFile
    @Binding var action: SourceAction?
    @State private var hovered: URL?
    let sources: ConversationSources
    @Binding var provider: String?

    var body: some View {
        if let action {
            VStack(alignment: .leading, spacing: 8) {
                Button { self.action = nil } label: {
                    Label("Sources", systemImage: "arrow.left").padding(5)
                }.buttonStyle(HoverButtonStyle())
                Text(action.label).font(DesktopFont.headline)
                ScrollView {
                    Text(action.detail).font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.padding(12)
        } else {
            sourceList
        }
    }

    private var sourceList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if provider != nil {
                    Button { provider = nil } label: {
                        Label("All sources", systemImage: "arrow.left").padding(5)
                    }.buttonStyle(HoverButtonStyle())
                }
                ForEach(sources.sortedProviders.filter { provider == nil || provider == $0.id }) { group in
                    HStack(spacing: 7) {
                        SourceProviderIcon(name: group.name)
                        Text(group.name).fontWeight(.medium)
                    }.foregroundStyle(.secondary).padding(.top, 7)
                    ForEach(group.sortedLinks) { link in
                        Button {
                            if link.url.isFileURL { openFile(PreviewFile(url: link.url)) }
                            else { openURL(link.url) }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: link.url.isFileURL ? "doc" : "link")
                                if link.hasDistinctTitle {
                                    Text(link.title)
                                }
                                Text(link.shortAddress).underline(hovered == link.url).foregroundStyle(hovered == link.url ? .primary : .secondary)
                                Spacer(minLength: 0)
                            }.lineLimit(1).truncationMode(.tail)
                            .padding(.horizontal, 7).frame(height: 27)
                        }
                        .buttonStyle(HoverButtonStyle())
                        .onHover { inside in
                            if inside { hovered = link.url } else if hovered == link.url { hovered = nil }
                        }
                        .accessibilityAddTraits(.isLink)
                        .azelHelp(link.url.isFileURL ? link.url.path : link.url.absoluteString)
                    }
                    ForEach(group.actions.values.sorted { ($0.label, $0.id) < ($1.label, $1.id) }) { action in
                        Button { self.action = action } label: {
                            Label(action.label, systemImage: "wrench").lineLimit(1).truncationMode(.tail)
                                .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(HoverButtonStyle()).azelHelp(action.label)
                    }
                }
                if sources.providers.isEmpty { Text("No sources used in this chat.").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }
}
