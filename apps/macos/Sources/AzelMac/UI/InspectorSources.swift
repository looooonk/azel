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
    @Binding var action: SourceSelection?
    let sources: ConversationSources
    @Binding var provider: String?

    var body: some View {
        if let action = action?.action(in: sources) {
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
                        SourceLinkRow(link: link)
                    }
                    ForEach(group.actions.values.sorted { ($0.label, $0.id) < ($1.label, $1.id) }) { action in
                        Button {
                            self.action = SourceSelection(provider: group.id, actionID: action.id)
                        } label: {
                            Label(action.label, systemImage: "wrench").lineLimit(1).truncationMode(.tail)
                                .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(HoverButtonStyle()).linkPointer().azelHelp(action.label)
                    }
                }
                if sources.providers.isEmpty { Text("No sources used in this chat.").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }
}

private struct SourceLinkRow: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.openTranscriptFile) private var openFile
    @State private var hovered = false
    let link: SourceLink

    var body: some View {
        let file = link.url.isFileURL
        let address = file ? link.shortAddress + (link.url.fragment.map { "#" + $0 } ?? "") : link.shortAddress
        Button {
            if file { openFile(PreviewFile(url: link.url)) }
            else { openURL(link.url) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: file ? "doc" : "link")
                if link.hasDistinctTitle {
                    Text(link.title).truncationMode(.tail)
                }
                Text(address)
                    .truncationMode(file ? .middle : .tail)
                    .underline(hovered)
                    .foregroundStyle(hovered ? .primary : .secondary)
                Spacer(minLength: 0)
            }.lineLimit(1)
            .padding(.horizontal, 7).frame(maxWidth: .infinity, alignment: .leading).frame(height: 27)
        }
        .buttonStyle(HoverButtonStyle())
        .onHover { hovered = $0 }
        .linkPointer()
        .accessibilityAddTraits(.isLink)
        .azelHelp(file ? address : link.url.absoluteString)
    }
}
