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
    @State private var expanded: Bool?
    @State private var hovering = false

    /// The space between the rows of the group's calls.
    static let callSpacing: CGFloat = 7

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
                ActivityShimmer(active: calls.contains { $0.toolStatus == "inProgress" }) {
                    HStack(spacing: 8) {
                        if agentAction != nil {
                            HStack(spacing: 3) { ForEach(agents.prefix(5)) { agent in AgentMark(agent: agent, size: 10.5) } }
                        } else { ToolIcon(kind: calls[0].toolKind) }
                        Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ClickButtonStyle())
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("\(calls.count) tool calls")

            // Collapsing rows fade inside the shrinking slot instead of over the rows that follow.
            DisclosureSlot {
                if isExpanded {
                    VStack(alignment: .leading, spacing: Self.callSpacing) {
                        if !gallery {
                            if let agentAction {
                                ForEach(agents) { agent in
                                    Button { openAgent(agent.id) } label: {
                                        HStack(spacing: 8) { AgentMark(agent: agent, size: 10.5); Text(agent.displayName + " " + agentAction) }
                                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                                }
                            } else { CallRows(calls: calls, cwd: cwd, layout: layout) }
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
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    window.record(id, height: height, in: layout)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
            anchors[.calls(id)] = anchor
        }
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
    @Environment(\.foldingHold) private var folding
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
        ActivityShimmer(active: true) {
            HStack(spacing: 6) {
                ActivityOrbit()
                Text(title)
            }
        }
        .font(DesktopFont.callout).foregroundStyle(.secondary)
    }
}

/// The timing of an active label's glint, which the orbit mark beside it follows.
private enum ActivityGlint {
    static let period: TimeInterval = 2.5
    /// How long the glint takes to cross the label. It rests past the end for the rest of the period.
    static let sweep: TimeInterval = 0.78
}

/// Azel's orbit mark at the label's size. Its planet circles once per sweep of the label's glint.
private struct ActivityOrbit: View {
    // Bolder than the large logo, so the ring, planet and gap stay legible at text size.
    static let mark = OrbitMark(major: 6.4, ring: 1.3, planet: 1.9, clearance: 1)
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.activityGlintMask) private var glintMask

    var body: some View {
        Group {
            // The glint's mask has a square here, which the glint cuts to the mark as the planet moves.
            if glintMask { Rectangle().fill(.foreground) } else {
                OrbitLayers(mark: Self.mark, period: ActivityGlint.period, moving: motion != nil && !reduceMotion)
            }
        }
        .frame(width: 15, height: 15)
        .anchorPreference(key: ActivityOrbitBounds.self, value: .bounds) { $0 }
        .accessibilityHidden(true)
    }
}

/// Where a label's orbit mark is, for the glint to take the mark's shape there.
private struct ActivityOrbitBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct ActivityGlintMaskKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    /// Whether the view draws into the glint's mask rather than on screen.
    var activityGlintMask: Bool {
        get { self[ActivityGlintMaskKey.self] }
        set { self[ActivityGlintMaskKey.self] = newValue }
    }
}

/// A glint that sweeps across `label` while it is active.
private struct ActivityShimmer<Label: View>: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    @ViewBuilder let label: Label

    var body: some View {
        label.overlayPreferenceValue(ActivityOrbitBounds.self) { orbit in
            if active && motion != nil && !reduceMotion {
                GeometryReader { geometry in
                    GlintLayers(label: label, orbit: orbit.map { geometry[$0] })
                }
                .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }
}

/// The glint, moved by Core Animation. It shows through the label's own shape and opacity.
private struct GlintLayers<Label: View>: NSViewRepresentable {
    let label: Label
    let orbit: CGRect?

    func makeNSView(context: Context) -> GlintView { GlintView() }

    func updateNSView(_ view: GlintView, context: Context) {
        view.fill(Rectangle().fill(Color.primary.opacity(0.75)).mask { label.environment(\.activityGlintMask, true) },
                  in: context.environment)
        view.orbit = orbit
    }

    final class GlintView: LayerMotionView {
        var orbit: CGRect? {
            didSet { if orbit != oldValue { needsLayout = true } }
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            let band = max(18, bounds.width * 0.34)
            let glint = LayerMotion.band(width: band, height: bounds.height)
            glint.position = CGPoint(x: bounds.width + band / 2, y: bounds.midY)
            let sweep = CAKeyframeAnimation(keyPath: "position.x")
            sweep.values = [-band / 2, bounds.width + band / 2, bounds.width + band / 2]
            sweep.keyTimes = [0, NSNumber(value: ActivityGlint.sweep / ActivityGlint.period), 1]
            glint.add(LayerMotion.repeating(sweep, period: ActivityGlint.period, on: host), forKey: "sweep")
            let outer = CALayer()
            outer.addSublayer(glint)
            guard let orbit else { return Motion(outer: outer) }
            // Everywhere but the mark's square, and the mark itself within it.
            let rest = CGMutablePath()
            rest.addRect(bounds)
            rest.addRect(orbit)
            let inner = CALayer()
            let around = LayerMotion.shape(rest, fillRule: .evenOdd)
            around.frame = bounds
            inner.addSublayer(around)
            let angle = OrbitMark.angle(after: 0, period: ActivityGlint.period)
            for part in ActivityOrbit.mark.layers(in: orbit, angle: angle, period: ActivityGlint.period,
                                                  epoch: LayerMotion.clockEpoch, on: host) {
                inner.addSublayer(part)
            }
            return Motion(outer: outer, inner: inner)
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
    var epoch = LayerMotion.clockEpoch

    func makeNSView(context: Context) -> OrbitView { OrbitView() }

    func updateNSView(_ view: OrbitView, context: Context) {
        view.fill(Rectangle().fill(.foreground), in: context.environment)
        view.show(mark, period: period, moving: moving, epoch: epoch)
    }

    final class OrbitView: LayerMotionView {
        private var shown: (mark: OrbitMark, period: TimeInterval, moving: Bool, epoch: Date)?

        func show(_ mark: OrbitMark, period: TimeInterval, moving: Bool, epoch: Date) {
            if let shown, shown.mark == mark, shown.period == period, shown.moving == moving, shown.epoch == epoch { return }
            shown = (mark, period, moving, epoch)
            needsLayout = true
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            guard let shown else { return Motion() }
            let mask = CALayer()
            for part in shown.mark.layers(in: bounds, angle: OrbitMark.angle(after: 0, period: shown.period),
                                          period: shown.moving ? shown.period : nil, epoch: shown.epoch, on: host) {
                mask.addSublayer(part)
            }
            return Motion(outer: mask)
        }
    }
}
