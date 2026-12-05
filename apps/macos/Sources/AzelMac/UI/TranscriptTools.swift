import AppKit
import SwiftUI

struct ToolGroup: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.desktopMotion) private var motion
    @Environment(\.openTranscriptAgent) private var openAgent
    let calls: [ChatMessage]
    let cwd: String
    @State private var expanded: Bool?
    @State private var hovering = false

    private var media: [TranscriptAsset] {
        var ids = Set<String>()
        return calls.flatMap { call in
            call.assets.filter { asset in
                (call.toolKind == .image || asset.mime.hasPrefix("image/") || call.toolKind == .other) &&
                    ids.insert(asset.id).inserted
            }
        }
    }
    private var agents: [DesktopAgent] {
        var seen = Set<String>()
        return calls.flatMap(\.agents).filter { seen.insert($0.id).inserted }
    }

    private var agentAction: String? {
        guard !agents.isEmpty, calls.allSatisfy({ $0.toolKind == .agent }) else { return nil }
        if calls.contains(where: { $0.title == "Started working" }) { return "started working" }
        if calls.allSatisfy({ $0.title == "Finished working" }) { return "finished working" }
        return nil
    }
    private var gallery: Bool { calls.allSatisfy(\.hasImageOutput) }
    private var isExpanded: Bool { expanded ?? (gallery || prefs.expandedTools) }
    private var title: String {
        if let agentAction { return agents.map(\.displayName).formatted(.list(type: .and)) + " " + agentAction }
        if calls.count == 1 {
            let call = calls[0]
            switch call.toolKind {
            case .image: return call.assets.contains(where: \.generatedImage) ? "Generated an image" : "Viewed an image"
            case .read: return "Read a file"
            case .command: return call.toolStatus == "failed" ? "Command failed" : "Ran a command"
            default: return call.title.isEmpty ? call.toolKind.summary : call.title
            }
        }
        var kinds: [ToolKind] = []
        for call in calls where !kinds.contains(call.toolKind) { kinds.append(call.toolKind) }
        if kinds == [.image] { return "Viewed \(calls.count) images" }
        return kinds.enumerated().map { index, kind in
            index == 0 ? kind.summary : kind.summary.lowercased()
        }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(motion) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 8) {
                    if agentAction != nil {
                        HStack(spacing: 3) { ForEach(agents.prefix(5)) { agent in AgentMark(agent: agent) } }
                    } else { Image(systemName: calls[0].toolKind.symbol).frame(width: 14) }
                    Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                }
                .modifier(ActivityShimmer(active: calls.contains { $0.toolStatus == "inProgress" }))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("\(calls.count) tool calls")

            if isExpanded {
                VStack(alignment: .leading, spacing: 7) {
                    if !gallery {
                        if let agentAction {
                            ForEach(agents) { agent in
                                Button { openAgent(agent.id) } label: {
                                    HStack(spacing: 8) { AgentMark(agent: agent); Text(agent.displayName + " " + agentAction) }
                                }.buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                        } else { ForEach(calls) { call in ToolDetailRow(call: call, cwd: cwd) } }
                    }
                    if !media.isEmpty { AssetCards(assets: media, cwd: cwd) }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(PanelColor.line).frame(width: 1) }
                .padding(.leading, 6)
            }
        }.font(prefs.conversationTypeface.font(size: max(11, prefs.textSize - 2)))
    }
}

private struct ToolDetailRow: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.openTranscriptAgent) private var openAgent
    let call: ChatMessage
    let cwd: String
    @State private var details = false
    @State private var hovered = false

    var body: some View {
        let title = call.title.isEmpty ? call.toolKind.summary : call.title
        VStack(alignment: .leading, spacing: 5) {
            if call.toolKind == .agent && !call.agents.isEmpty {
                ForEach(call.agents) { agent in
                    Button { openAgent(agent.id) } label: {
                        HStack(spacing: 8) { AgentMark(agent: agent); Text(agent.displayName + " · " + call.title) }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            } else if call.toolKind == .read, let url = call.assets.first?.destination(cwd: cwd), url.isFileURL {
                HStack(spacing: 8) {
                    Image(systemName: call.toolKind.symbol).frame(width: 14)
                    HStack(spacing: 3) {
                        Text("Read")
                        Button(url.lastPathComponent) { openFile(PreviewFile(url: url)) }
                            .buttonStyle(.plain).underline(pattern: .dot)
                            .onHover { hovered = $0 }
                            .transcriptLinkHint(url)
                    }
                }.lineLimit(1).truncationMode(.tail).foregroundStyle(hovered ? .primary : .secondary)
            } else {
                Button { withAnimation(motion) { details.toggle() } } label: {
                    HStack(spacing: 8) {
                        Image(systemName: call.toolKind.symbol).frame(width: 14)
                        Text(verbatim: title.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .lineLimit(1).truncationMode(.tail)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(hovered ? .primary : .secondary)
                    .onHover { hovered = $0 }
            }
            if details {
                ToolOutput(call: call, cwd: cwd)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

private struct ToolOutput: View {
    let call: ChatMessage
    let cwd: String
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(call.toolKind == .command ? "Shell" : call.title).font(DesktopFont.caption)
            if call.toolKind == .command {
                Text(verbatim: "$ " + (call.rawCommand ?? call.title))
                    .font(.system(size: 11, design: .monospaced)).lineLimit(2).textSelection(.enabled)
            }
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: call.text)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(.trailing, 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 22, maxHeight: 148)
            .overlay(alignment: .topTrailing) {
                SymbolButton(title: "Copy output", symbol: copied ? "checkmark" : "doc.on.doc", side: 20) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(call.text, forType: .string)
                    copied = true
                }
                .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 4))
            }
            if call.toolKind == .edit { AssetCards(assets: call.assets, cwd: cwd) }
            if let status = call.toolStatus {
                HStack { Spacer(); Label(status == "completed" ? "Success" : status.capitalized,
                                         systemImage: status == "completed" ? "checkmark" : "circle") }
                    .font(DesktopFont.caption)
            }
        }.foregroundStyle(.secondary).padding(7)
            .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelColor.line) }
    }
}

/// The filmed active label has a short sweep followed by a longer dim interval.
struct ActiveTranscriptLabel: View {
    let title: String
    var symbol = "sparkle"
    var body: some View {
        Label(title, systemImage: symbol).font(DesktopFont.callout).foregroundStyle(.secondary)
            .modifier(ActivityShimmer(active: true))
    }
}

private struct ActivityShimmer: ViewModifier {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if active && motion != nil && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { clock in
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        let phase = clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.5)
                        let band = max(18, width * 0.34)
                        LinearGradient(colors: [.clear, .primary.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: band)
                            .offset(x: (width + band) * min(1, phase / 0.78) - band)
                    }
                }.mask(content).accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }
}
