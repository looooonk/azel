import AppKit
import SwiftUI

struct ToolGroup: View {
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.desktopMotion) private var motion
    @Environment(\.transcriptFolding) private var folding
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
        VStack(alignment: .leading, spacing: 0) {
            Button {
                folding?.hold()
                withAnimation(motion) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 8) {
                    if agentAction != nil {
                        HStack(spacing: 3) { ForEach(agents.prefix(5)) { agent in AgentMark(agent: agent, size: 10.5) } }
                    } else { ToolIcon(kind: calls[0].toolKind) }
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

            // Collapsing rows fade inside the shrinking slot instead of over the rows that follow.
            DisclosureSlot {
                if isExpanded {
                    VStack(alignment: .leading, spacing: 7) {
                        if !gallery {
                            if let agentAction {
                                ForEach(agents) { agent in
                                    Button { openAgent(agent.id) } label: {
                                        HStack(spacing: 8) { AgentMark(agent: agent, size: 10.5); Text(agent.displayName + " " + agentAction) }
                                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                                }
                            } else { ForEach(calls) { call in ToolDetailRow(call: call, cwd: cwd) } }
                        }
                        if !media.isEmpty { AssetCards(assets: media, cwd: cwd) }
                    }
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) { Rectangle().fill(PanelColor.line).frame(width: 1) }
                    .padding(.leading, 6)
                    .padding(.top, 7)
                }
            }
        }.font(prefs.conversationTypeface.font(size: max(11, prefs.textSize - 2)))
    }
}

private struct ToolIcon: View {
    let kind: ToolKind
    @Environment(DesktopPreferences.self) private var prefs

    var body: some View {
        let side = max(9, prefs.textSize - 4)
        Group {
            if kind == .command {
                Canvas { context, size in
                    let box = CGRect(origin: .zero, size: size).insetBy(dx: 0.7, dy: 0.7)
                    var icon = Path(roundedRect: box, cornerRadius: 2)
                    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                        CGPoint(x: x * size.width, y: y * size.height)
                    }
                    icon.move(to: point(0.25, 0.32))
                    icon.addLine(to: point(0.43, 0.49))
                    icon.addLine(to: point(0.25, 0.66))
                    icon.move(to: point(0.53, 0.67))
                    icon.addLine(to: point(0.73, 0.67))
                    context.stroke(icon, with: .foreground, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                }.frame(width: side, height: side)
            } else {
                Image(systemName: kind.symbol).font(.system(size: side))
            }
        }.frame(width: 14).accessibilityHidden(true)
    }
}

private struct ToolDetailRow: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.transcriptFolding) private var folding
    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.openTranscriptAgent) private var openAgent
    let call: ChatMessage
    let cwd: String
    @State private var details = false
    @State private var hovered = false

    var body: some View {
        let title = call.title.isEmpty ? call.toolKind.summary : call.title
        VStack(alignment: .leading, spacing: 0) {
            if call.toolKind == .agent && !call.agents.isEmpty {
                ForEach(call.agents) { agent in
                    Button { openAgent(agent.id) } label: {
                        HStack(spacing: 8) { AgentMark(agent: agent, size: 10.5); Text(agent.displayName + " · " + call.title) }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            } else if call.toolKind == .read, let url = call.assets.first?.destination(cwd: cwd), url.isFileURL {
                HStack(spacing: 8) {
                    ToolIcon(kind: call.toolKind)
                    HStack(spacing: 3) {
                        Text("Read")
                        Button(url.lastPathComponent) { openFile(PreviewFile(url: url)) }
                            .buttonStyle(.plain).underline(pattern: .dot)
                            .onHover { hovered = $0 }
                            .transcriptLinkHint(url)
                    }
                }.lineLimit(1).truncationMode(.tail).foregroundStyle(hovered ? .primary : .secondary)
            } else {
                Button { folding?.hold(); withAnimation(motion) { details.toggle() } } label: {
                    HStack(spacing: 8) {
                        ToolIcon(kind: call.toolKind)
                        Text(verbatim: title.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .lineLimit(1).truncationMode(.tail)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(hovered ? .primary : .secondary)
                    .onHover { hovered = $0 }
            }
            DisclosureSlot {
                if details {
                    ToolOutput(call: call, cwd: cwd).padding(.top, 5).transition(.opacity)
                }
            }
        }
    }
}

/// Clips disclosed content to its own animated height, independently of the header above it,
/// so content fading in or out never draws over the rows below.
struct DisclosureSlot<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }.clipped()
    }
}

private struct ToolOutput: View {
    let call: ChatMessage
    let cwd: String
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(call.toolKind == .command ? "Shell" : call.title).font(DesktopFont.caption)
                Spacer()
                SymbolButton(title: "Copy output", symbol: copied ? "checkmark" : "doc.on.doc", side: 20) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(call.text, forType: .string)
                    copied = true
                }
            }
            if let command = call.rawCommand {
                ToolOutputText(value: "$ " + command, label: "Command", maxHeight: 64)
            } else if let arguments = call.toolArguments {
                ToolOutputText(value: arguments, label: "Tool arguments", maxHeight: 64)
            } else if call.toolKind == .command {
                ToolOutputText(value: call.title, label: "Command", maxHeight: 64)
            }
            Rectangle().fill(PanelColor.secondaryInk.opacity(0.35)).frame(height: 1)
            ToolOutputText(value: call.text, label: "Tool output", maxHeight: 148)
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
    var body: some View {
        HStack(spacing: 6) {
            ActivityOrbit()
            Text(title)
        }
        .font(DesktopFont.callout).foregroundStyle(.secondary)
        .modifier(ActivityShimmer(active: true))
    }
}

/// Azel's orbit mark at the label's size. Its planet circles once per sweep of the label's glint.
private struct ActivityOrbit: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Bolder than the large logo, so the ring, planet and gap stay legible at text size.
    private static let mark = OrbitMark(major: 6.4, ring: 1.3, planet: 1.9, clearance: 1)

    var body: some View {
        let moving = motion != nil && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { clock in
            Canvas { context, size in
                // The glint's clock keeps the planet in step with every sweep.
                let elapsed = moving ? clock.date.timeIntervalSinceReferenceDate : 0
                Self.mark.clip(&context, in: size, angle: OrbitMark.angle(after: elapsed, period: ActivityShimmer.period))
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .foreground)
            }
        }
        .frame(width: 15, height: 15).accessibilityHidden(true)
    }
}

private struct ActivityShimmer: ViewModifier {
    static let period: TimeInterval = 2.5
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if active && motion != nil && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { clock in
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        let phase = clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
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
