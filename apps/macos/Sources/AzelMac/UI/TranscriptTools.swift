import AppKit
import SwiftUI

struct ToolGroup: View {
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding
    @Environment(\.openTranscriptAgent) private var openAgent
    let calls: [ChatMessage]
    let cwd: String
    /// The layout of the transcript the group is in. With a window in the environment, a long group lays out
    /// only the rows near the viewport.
    var layout: TranscriptWindow.Layout?
    var disclosure = TranscriptDisclosure()
    @State private var hovering = false

    /// The space between the rows of the group's calls.
    static let callSpacing: CGFloat = 7

    private func isExpanded(_ tools: ToolGroupPresentation) -> Bool {
        disclosure.isOpen(.tools(calls[0].id), fallback: tools.isGallery ? prefs.expandedImages : prefs.expandedTools)
    }

    var body: some View {
        let tools = ToolGroupPresentation(calls), summary = tools.summary
        let expanded = isExpanded(tools)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                folding?.hold()
                // Another row may have toggled the group since this one last updated.
                withAnimation(motion) { disclosure.set(.tools(calls[0].id), open: !isExpanded(tools)) }
            } label: {
                HStack(spacing: 8) {
                    if tools.finishedAgentAction != nil {
                        HStack(spacing: 3) { ForEach(tools.agents.prefix(5)) { agent in AgentMark(agent: agent, size: 10.5) } }
                    } else {
                        ToolIcon(kind: summary.kind, progress: summary.progress)
                    }
                    ActivityShimmer(active: summary.progress == .running) {
                        Text(verbatim: tools.title).lineLimit(1).truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ClickButtonStyle())
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
            .onChange(of: calls[0].id) { hovering = false }
            .accessibilityValue("\(summary.progress.rawValue), \(expanded ? "Expanded" : "Collapsed")")
            .accessibilityHint("\(calls.count) tool calls")

            // Collapsing rows fade inside the shrinking slot instead of over the rows that follow.
            DisclosureSlot {
                if expanded {
                    VStack(alignment: .leading, spacing: Self.callSpacing) {
                        if !tools.isGallery {
                            if let agentAction = tools.finishedAgentAction {
                                ForEach(tools.agents) { agent in
                                    Button { openAgent(agent.id) } label: {
                                        HStack(spacing: 8) { AgentMark(agent: agent, size: 10.5); Text(agent.displayName + " " + agentAction) }
                                    }.buttonStyle(.plain).linkPointer().foregroundStyle(.secondary)
                                }
                            } else { CallRows(calls: calls, cwd: cwd, layout: layout) }
                        }
                        let media = tools.media
                        if !media.isEmpty { AssetCards(assets: media, cwd: cwd).id(calls[0].id) }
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

/// A tool group's call rows. With a window, they lay out in runs, each only while near the viewport, since an agent
/// can run a hundred commands in a row, and laying out every row took 90 ms to expand them.
private struct CallRows: View {
    @Environment(\.transcriptWindow) private var window
    let calls: [ChatMessage]
    let cwd: String
    let layout: TranscriptWindow.Layout?

    private static let runLength = 10

    var body: some View {
        if let window, let layout {
            // Runs start at fixed calls, so as calls stream in, the earlier runs and their rows' state stay.
            var offset: CGFloat = 0, previous: String?
            let runs = stride(from: 0, to: calls.count, by: Self.runLength).map { start in
                let run = Array(calls[start..<min(start + Self.runLength, calls.count)])
                let id = run[0].id + " calls"
                defer {
                    offset += window.height(ofCalls: id, count: run.count, in: layout) + ToolGroup.callSpacing
                    previous = id
                }
                return (id: id, calls: run, offset: offset, previous: previous)
            }
            ForEach(runs, id: \.id) { run in
                CallRun(id: run.id, calls: run.calls, cwd: cwd, offset: run.offset, previous: run.previous,
                        layout: layout, window: window)
            }
        } else {
            ForEach(calls) { call in ToolDetailRow(call: call, cwd: cwd) }
        }
    }
}

/// A run of a tool group's call rows, or the room it takes while it does not lay out.
private struct CallRun: View {
    let id: String
    let calls: [ChatMessage]
    let cwd: String
    /// How far below the group's first row the run is estimated to start.
    let offset: CGFloat
    /// The identifier of the run before it in its group, if any.
    let previous: String?
    let layout: TranscriptWindow.Layout
    let window: TranscriptWindow

    var body: some View {
        Group {
            if let standIn = window.standIn(forRun: id, startingAt: offset, after: previous,
                                            height: { window.height(ofCalls: id, count: calls.count, in: layout) }) {
                Color.clear.frame(height: standIn)
            } else {
                VStack(alignment: .leading, spacing: ToolGroup.callSpacing) {
                    ForEach(calls) { call in ToolDetailRow(call: call, cwd: cwd) }
                }
                .recordHeight(of: id, rowCount: calls.count, layout: layout, in: window)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
            anchors[.calls(id)] = .init(bounds: anchor)
        }
    }
}

private struct ToolIcon: View {
    let kind: ToolKind
    let progress: ToolProgress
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
        }.frame(width: 14)
            .overlay { ToolIndicator(progress: progress, side: side) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(progress.rawValue)
    }
}

private struct ToolDetailRow: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding
    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.openTranscriptAgent) private var openAgent
    let call: ChatMessage
    let cwd: String
    var disclosure = TranscriptDisclosure()
    @State private var hovered = false

    var body: some View {
        let details = disclosure.isOpen(.output(call.id))
        VStack(alignment: .leading, spacing: 0) {
            if call.toolKind == .agent && !call.agents.isEmpty {
                ForEach(call.agents) { agent in
                    Button { openAgent(agent.id) } label: {
                        HStack(spacing: 8) {
                            AgentMark(agent: agent, size: 10.5)
                                .overlay { ToolIndicator(progress: call.progress, side: 10.5) }
                            Text(agent.displayName + " · " + call.title)
                        }
                    }.buttonStyle(.plain).linkPointer().foregroundStyle(.secondary)
                }
            } else if call.toolKind == .read, call.progress == .finished,
                      let url = call.assets.first?.destination(cwd: cwd), url.isFileURL {
                HStack(spacing: 8) {
                    ToolIcon(kind: call.toolKind, progress: call.progress)
                    HStack(spacing: 3) {
                        Text("Read")
                        Button(url.lastPathComponent) { openFile(PreviewFile(url: url)) }
                            .buttonStyle(.plain).underline(pattern: .dot).linkPointer()
                            .onHover { hovered = $0 }
                            .transcriptLinkHint(url)
                    }
                }.lineLimit(1).truncationMode(.tail).foregroundStyle(hovered ? .primary : .secondary)
            } else {
                Button {
                    folding?.hold()
                    withAnimation(motion) { disclosure.set(.output(call.id), open: !details) }
                } label: {
                    HStack(spacing: 8) {
                        ToolIcon(kind: call.toolKind, progress: call.progress)
                        Text(verbatim: call.toolTitle.split(whereSeparator: \.isNewline).joined(separator: " "))
                            .lineLimit(1).truncationMode(.tail)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(ClickButtonStyle()).foregroundStyle(hovered ? .primary : .secondary)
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
///
/// The slot spans the full width even while empty. Sized to its content, it would grow from
/// zero width too, and the clip would reveal the content diagonally instead of downward.
struct DisclosureSlot<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
    }
}

/// Runs a button's action when it is clicked, without the pressed state the plain style tracks. Tracking it in
/// each row took over a quarter of the time to expand a long tool group.
struct ClickButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onTapGesture(perform: configuration.trigger)
    }
}

private struct ToolOutput: View {
    let call: ChatMessage
    let cwd: String
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(call.rawCommand != nil || call.toolKind == .command ? "Shell" : call.title)
                    .font(DesktopFont.caption).lineLimit(2)
                Spacer()
                SymbolButton(title: "Copy output", symbol: copied ? "checkmark" : "doc.on.doc", side: 20) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(call.text, forType: .string)
                    copied = true
                }
                .disabled(call.text.isEmpty)
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(1.2)); copied = false } catch {}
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
                HStack {
                    Spacer()
                    switch status {
                    case "completed": Label("Success", systemImage: "checkmark")
                    case "inProgress": Label("In progress", systemImage: "circle")
                    case "failed", "declined": Label(status.capitalized, systemImage: "xmark.circle")
                    default: Label(status.capitalized, systemImage: "circle")
                    }
                }.font(DesktopFont.caption)
            }
        }.foregroundStyle(.secondary).padding(7)
            .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelColor.line) }
    }
}
