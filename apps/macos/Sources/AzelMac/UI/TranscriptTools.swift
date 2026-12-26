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

    private var media: [TranscriptAsset] {
        var ids = Set<String>()
        return calls.flatMap { call in
            call.assets.filter { asset in
                // Separate views of the same path can show different screenshots.
                if call.toolKind == .image { return true }
                return (asset.mime.hasPrefix("image/") || call.toolKind == .other) && ids.insert(asset.id).inserted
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
    private var gallery: Bool {
        calls.allSatisfy { $0.hasImageOutput && $0.toolStatus != "failed" && $0.toolStatus != "declined" }
    }
    private var isExpanded: Bool {
        disclosure.isOpen(.tools(calls[0].id), fallback: gallery ? prefs.expandedImages : prefs.expandedTools)
    }
    private func title(_ summary: ToolSummary) -> String {
        if let counts = summary.counts { return counts }
        if summary.progress == .running {
            switch summary.kind {
            case .command: return calls.count == 1 ? "Running a command" : "Running commands"
            case .read: return "Reading a file"
            case .search: return "Searching files"
            case .list: return "Listing files"
            case .edit: return "Editing files"
            case .web: return "Searching the web"
            case .image: return "Working with an image"
            case .wait: return "Waiting"
            case .agent: return "Agent tool running"
            case .other: return calls[0].title.isEmpty ? "Running a tool" : "Running " + calls[0].title
            }
        }
        if let agentAction { return agents.map(\.displayName).formatted(.list(type: .and)) + " " + agentAction }
        if calls.count == 1 {
            let call = calls[0]
            if call.toolStatus == "declined" { return "Tool call declined" }
            if call.progress == .stopped { return "Tool call stopped" }
            if call.toolStatus == "failed" {
                switch call.toolKind {
                case .read: return "File read failed"
                case .command: return "Command failed"
                case .search, .web: return "Search failed"
                case .list: return "Could not list files"
                case .edit: return "Edit failed"
                default: return call.title.isEmpty ? "Tool call failed" : call.title + " failed"
                }
            }
            switch call.toolKind {
            case .image: return call.assets.contains(where: \.generatedImage) ? "Generated an image" : "Viewed an image"
            case .read: return "Read a file"
            case .command: return "Ran a command"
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
        let summary = ToolSummary(calls)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                folding?.hold()
                withAnimation(motion) { disclosure.set(.tools(calls[0].id), open: !isExpanded) }
            } label: {
                HStack(spacing: 8) {
                    if agentAction != nil && summary.progress == .finished {
                        HStack(spacing: 3) { ForEach(agents.prefix(5)) { agent in AgentMark(agent: agent, size: 10.5) } }
                    } else {
                        ToolIcon(kind: summary.kind, progress: summary.progress)
                    }
                    ActivityShimmer(active: summary.progress == .running) {
                        Text(verbatim: title(summary)).lineLimit(1).truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ClickButtonStyle())
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
            .onChange(of: calls[0].id) { hovering = false }
            .accessibilityValue("\(summary.progress.rawValue), \(isExpanded ? "Expanded" : "Collapsed")")
            .accessibilityHint("\(calls.count) tool calls")

            // Collapsing rows fade inside the shrinking slot instead of over the rows that follow.
            DisclosureSlot {
                if isExpanded {
                    VStack(alignment: .leading, spacing: Self.callSpacing) {
                        if !gallery {
                            if let agentAction, summary.progress == .finished {
                                ForEach(agents) { agent in
                                    Button { openAgent(agent.id) } label: {
                                        HStack(spacing: 8) { AgentMark(agent: agent, size: 10.5); Text(agent.displayName + " " + agentAction) }
                                    }.buttonStyle(.plain).linkPointer().foregroundStyle(.secondary)
                                }
                            } else { CallRows(calls: calls, cwd: cwd, layout: layout) }
                        }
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
        let title = call.title.isEmpty ? call.toolKind.summary : call.title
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
                        Text(verbatim: title.split(whereSeparator: \.isNewline).joined(separator: " "))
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

/// The filmed active label has a short sweep followed by a longer dim interval.
struct ActiveTranscriptLabel: View {
    let title: String
    var rate: Int?
    var elapsed: String?

    var body: some View {
        ActivityShimmer(active: true) {
            HStack(spacing: 6) {
                ActivityOrbit()
                Text(title)
                if let rate {
                    Text("·").accessibilityHidden(true)
                    Text("\(rate) tok/s").monospacedDigit()
                }
                if let elapsed {
                    Text("·").accessibilityHidden(true)
                    Text(elapsed).monospacedDigit()
                }
            }
        }
        .font(DesktopFont.callout).foregroundStyle(.secondary)
    }
}

/// Titles share a slower sweep with each other. Working labels and their
/// orbit marks stay on their own clock.
enum ActivityGlint {
    case working, sessionTitle

    var period: TimeInterval { self == .sessionTitle ? 3.6 : 2.5 }
    private var sweep: TimeInterval { self == .sessionTitle ? 1.85 : 0.78 }

    var color: Color {
        switch self {
        case .working: Color.primary.opacity(0.75)
        // Fade toward the canvas inside the glyphs, including on light themes.
        case .sessionTitle: PanelColor.canvas.opacity(0.46)
        }
    }

    /// A view inside the label passes the label's frame to show its own part of the sweep.
    func band(across label: CGRect, height: CGFloat, on host: CALayer) -> CAGradientLayer {
        let width = max(18, label.width * (self == .sessionTitle ? 0.58 : 0.34))
        let band = LayerMotion.band(width: width, height: height)
        let rest = label.maxX + width / 2
        band.position = CGPoint(x: rest, y: height / 2)
        let pass = CAKeyframeAnimation(keyPath: "position.x")
        pass.values = [label.minX - width / 2, rest, rest]
        pass.keyTimes = [0, NSNumber(value: sweep / period), 1]
        band.add(LayerMotion.repeating(pass, period: period, on: host), forKey: "sweep")
        return band
    }
}

/// Azel's orbit mark at the label's size. Its planet circles once per sweep of the label's glint.
struct ActivityOrbit: View {
    // Bolder than the large logo, so the ring, planet and gap stay legible at text size.
    static let mark = OrbitMark(major: 6.4, ring: 1.3, planet: 1.9, clearance: 1)
    // WorkspaceView resolves both the system and app Reduce Motion settings.
    @Environment(\.desktopMotion) private var motion
    @Environment(\.activityGlintMask) private var glintMask
    @Environment(\.activityGlintLabel) private var glintLabel

    var body: some View {
        Group {
            // The mark shows its own part of the glint, so the label's glint passes over empty space here.
            if glintMask { Color.clear } else {
                OrbitLayers(mark: Self.mark, period: ActivityGlint.working.period, moving: motion != nil,
                            glint: glintLabel)
            }
        }
        .frame(width: 15, height: 15)
        .anchorPreference(key: ActivityOrbitBounds.self, value: .bounds) { $0 }
        .accessibilityHidden(true)
    }
}

/// Where a label's orbit mark is, for the mark to find the label's glint.
private struct ActivityOrbitBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct ActivityGlintMaskKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ActivityGlintLabelKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

private extension EnvironmentValues {
    /// Whether the view draws into the glint's mask rather than on screen.
    var activityGlintMask: Bool {
        get { self[ActivityGlintMaskKey.self] }
        set { self[ActivityGlintMaskKey.self] = newValue }
    }

    /// While a label's glint runs, the label's frame in the coordinates of its orbit mark.
    var activityGlintLabel: CGRect? {
        get { self[ActivityGlintLabelKey.self] }
        set { self[ActivityGlintLabelKey.self] = newValue }
    }
}

/// A glint that sweeps across `label` while it is active.
private struct ActivityShimmer<Label: View>: View {
    @Environment(\.desktopMotion) private var motion
    let active: Bool
    @ViewBuilder let label: Label
    /// The label's frame in the coordinates of its orbit mark, which shows its own part of the glint.
    @State private var markLabel: CGRect?

    var body: some View {
        let glinting = active && motion != nil
        label.environment(\.activityGlintLabel, glinting ? markLabel : nil)
            .overlayPreferenceValue(ActivityOrbitBounds.self) { orbit in
                if glinting {
                    GeometryReader { geometry in
                        let frame = orbit.map { anchor in
                            let mark = geometry[anchor]
                            // Only the horizontal offset affects the sweep.
                            // Vertical pixel alignment varies as the chat scrolls
                            // and would keep rebuilding the entire orbit.
                            return CGRect(origin: CGPoint(x: -mark.minX, y: 0), size: geometry.size)
                        }
                        GlintLayers(label: label).onChange(of: frame, initial: true) { markLabel = $1 }
                    }
                    .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }
}

/// The glint, moved by Core Animation. It shows through the label's own shape and opacity.
struct GlintLayers<Label: View>: NSViewRepresentable {
    let label: Label
    var glint: ActivityGlint = .working

    func makeNSView(context: Context) -> GlintView { GlintView() }

    func updateNSView(_ view: GlintView, context: Context) {
        view.glint = glint
        view.fill(Rectangle().fill(glint.color).mask { label.environment(\.activityGlintMask, true) },
                  in: context.environment)
    }

    final class GlintView: LayerMotionView {
        var glint: ActivityGlint = .working {
            didSet { if glint != oldValue { needsLayout = true } }
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            let outer = CALayer()
            outer.addSublayer(glint.band(across: bounds, height: bounds.height, on: host))
            return Motion(outer: outer)
        }
    }
}

/// An orbit mark in the foreground style, its planet moved by Core Animation.
struct OrbitLayers: NSViewRepresentable {
    let mark: OrbitMark
    /// Seconds per orbit.
    let period: TimeInterval
    /// Whether the planet moves. A still one stays where the still logo draws it.
    let moving: Bool
    /// The frame, in the mark's coordinates, of a label whose glint passes over the mark.
    ///
    /// The mark lights its part of the glint inside its own shape. A copy of the mark in the label's glint
    /// view snapped to the pixel grid apart from this one, and on 1x displays lit thin lines around it.
    var glint: CGRect?
    var epoch = LayerMotion.clockEpoch

    func makeNSView(context: Context) -> OrbitView { OrbitView() }

    func updateNSView(_ view: OrbitView, context: Context) {
        view.fill(Rectangle().fill(.foreground), in: context.environment)
        view.show(OrbitView.Shown(mark: mark, period: period, moving: moving, epoch: epoch, glint: glint,
                                  glintColor: ActivityGlint.working.color.resolve(in: context.environment).cgColor))
    }

    final class OrbitView: LayerMotionView {
        struct Shown: Equatable {
            let mark: OrbitMark
            let period: TimeInterval
            let moving: Bool
            let epoch: Date
            let glint: CGRect?
            let glintColor: CGColor
        }

        private var shown: Shown?

        func show(_ shown: Shown) {
            guard shown != self.shown else { return }
            self.shown = shown
            needsLayout = true
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            guard let shown else { return Motion() }
            let mask = CALayer()
            for part in shown.mark.layers(in: bounds, angle: OrbitMark.angle(after: 0, period: shown.period),
                                          period: shown.moving ? shown.period : nil, epoch: shown.epoch, on: host) {
                mask.addSublayer(part)
            }
            guard let label = shown.glint else { return Motion(outer: mask) }
            let glint = CALayer()
            glint.backgroundColor = shown.glintColor
            glint.mask = ActivityGlint.working.band(across: label, height: bounds.height, on: host)
            return Motion(outer: mask, overlay: glint)
        }
    }
}
