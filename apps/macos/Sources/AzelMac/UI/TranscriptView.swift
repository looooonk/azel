import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Only the main transcript owns a writable chat. Inspectors also render TranscriptRows.
    @Entry var turnActions: DesktopStore? = nil
}

struct TranscriptView: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @State private var end = TranscriptEnd()
    @State private var indicatorReady = false
    @State private var gutter = TranscriptColumn.systemGutter
    @State private var folding = FoldingHold()
    @State private var turnWindow = TranscriptWindow()
    var lane = SummaryLane(width: 0, visible: false)

    var body: some View {
        GeometryReader { viewport in
            let width = viewport.size.width - lane.inset
            let column = TranscriptColumn(viewport: width, gutter: max(0, gutter - lane.inset))
            transcript(column, height: viewport.size.height)
        }
    }

    private func transcript(_ column: TranscriptColumn, height: CGFloat) -> some View {
        // The window reads it only to choose the turns a chat opens with, so it stays out of the rows' inputs.
        turnWindow.viewportHeight = height
        let layout = TranscriptWindow.Layout(width: column.width - 48, textSize: prefs.textSize,
                                             typeface: prefs.conversationTypeface, expandedTools: prefs.expandedTools,
                                             expandedImages: prefs.expandedImages)
        return ScrollView {
            // The window lays out only the turns near the viewport, and holds the others' room.
            VStack(alignment: .leading, spacing: TranscriptRows.turnSpacing) { TranscriptContent(layout: layout) }
            .environment(\.foldingHold, folding)
            .environment(\.transcriptWindow, turnWindow)
            .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 35)
            .frame(width: column.width)
            .backgroundPreferenceValue(TranscriptReadingAnchors.self) { anchors in
                GeometryReader { geometry in
                    TranscriptScrollPosition(indicatorReady: $indicatorReady, gutter: $gutter, loading: store.loading, end: end,
                                             follows: prefs.followReplies, working: store.busy, folding: folding,
                                             turnWindow: turnWindow,
                                             width: geometry.size.width, frames: TranscriptReadingAnchors.frames(anchors, in: geometry))
                }
            }
            // Move only the document, keeping the native scroller at the window edge.
            .frame(width: column.width + column.leading, alignment: .trailing)
            .modifier(lane.slide)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 14)
                Rectangle()
            }
            // Keep the native gutter at its final width throughout history layout.
            // In particular, the macOS Always preference can override scrollIndicators(.hidden).
            .padding(.trailing, indicatorReady ? 0 : NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
        }
        .overlay(alignment: .bottom) { JumpToLatestButton(end: end).modifier(lane) }
        .onChange(of: store.loading) { _, loading in if !loading && end.atBottom { end.jump() } }
        .onChange(of: store.sentCount) { end.jump() }
    }
}

private struct JumpToLatestButton: View {
    @Environment(DesktopStore.self) private var store
    let end: TranscriptEnd

    var body: some View {
        if !end.atBottom {
            Button(action: end.jump) {
                JumpToLatestMark(working: store.busy)
            }.buttonStyle(.plain).azelHelp("Jump to latest message").accessibilityLabel("Jump to latest message")
        }
    }
}

/// The transcript's rows. They read the store themselves, so a streamed update re-runs neither the
/// viewport's geometry reader nor the scroll position around them.
private struct TranscriptContent: View {
    @Environment(DesktopStore.self) private var store
    let layout: TranscriptWindow.Layout

    var body: some View {
        if store.turns.isEmpty && store.loading {
            TranscriptPlaceholder()
        } else {
            let last = store.turns.last?.messages.last
            TranscriptRows(turns: store.turns, cwd: store.cwd, layout: layout)
                .environment(\.turnActions, store)
                .environment(\.streamingReplyID, store.busy && last?.role == .assistant ? last?.id : nil)
        }
        if store.busy && !(store.turns.isEmpty && store.loading) {
            LiveTranscriptActivity()
        }
    }
}

/// Rate samples and tool activity change independently of conversation text.
private struct LiveTranscriptActivity: View {
    @Environment(DesktopStore.self) private var store

    var body: some View {
        if let start = store.liveTurnStarted {
            TimelineView(.periodic(from: start, by: 1)) { tick in
                let seconds = Int(exactly: max(0, tick.date.timeIntervalSince(start)).rounded(.down)) ?? 0
                ActiveTranscriptLabel(title: store.activeLabel, rate: store.liveOutputRate,
                                      elapsed: TranscriptPresentation.compactDuration(seconds: seconds))
            }
        } else {
            ActiveTranscriptLabel(title: store.activeLabel, rate: store.liveOutputRate)
        }
    }
}

/// Places the transcript column the same way whether or not a legacy scroller currently narrows the document,
/// so opening or closing a disclosure never moves the conversation sideways.
struct TranscriptColumn {
    /// The width of the column, including its horizontal padding.
    let width: CGFloat
    /// The column's distance from the leading edge of the scroll view.
    let leading: CGFloat

    /// The vertical scroller's share of the document width under the current system setting.
    static var systemGutter: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    /// - Parameters:
    ///   - viewport: The scroll view's full width.
    ///   - gutter: The width a visible legacy scroller takes from the document, or zero for overlay scrollers.
    ///   - maxWidth: The widest the column grows.
    init(viewport: CGFloat, gutter: CGFloat, maxWidth: CGFloat = 784) {
        let lane = max(0, viewport - gutter)
        width = min(maxWidth, lane)
        // Center under the composer, which ignores the scroller, unless that would reach under the scroller.
        leading = min((viewport - width) / 2, lane - width)
    }
}

/// Conversation turns in the transcript's own geometry while a chat's history loads.
struct TranscriptPlaceholder: View {
    /// The share of the width each user bubble covers, its height, and the lines of the reply after it.
    private static let turns: [(bubble: CGFloat, height: CGFloat, reply: [CGFloat])] = [
        (0.44, 40, [0.97, 0.93, 0.99, 0.56]),
        (0.3, 40, [0.95, 0.9, 0.97, 0.94, 0.38]),
        (0.52, 62, [0.9, 0.96, 0.5]),
    ]

    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(Self.turns.indices, id: \.self) { index in
                    let turn = Self.turns[index]
                    SkeletonBar(fraction: turn.bubble, height: turn.height, radius: 20, trailing: true)
                    VStack(alignment: .leading, spacing: 13) {
                        SkeletonBar(width: 92, height: 9).padding(.bottom, 2)
                        ForEach(turn.reply.indices, id: \.self) { line in
                            SkeletonBar(fraction: turn.reply[line], height: 10)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 736)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading messages")
    }
}

private struct JumpToLatestMark: View {
    let working: Bool
    @Environment(\.desktopMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if working { WaveLayers(moving: !reduceMotion && motion != nil) } else {
                Image(systemName: "arrow.down").font(.system(size: 12))
            }
        }
        .foregroundStyle(.secondary).frame(width: 30, height: 30)
        .background(PanelColor.canvas, in: Circle())
        .overlay { Circle().strokeBorder(PanelColor.line) }
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        .contentShape(Circle())
    }
}

/// Three dots in the foreground style that rise and brighten in turn, moved by Core Animation.
private struct WaveLayers: NSViewRepresentable {
    let moving: Bool

    func makeNSView(context: Context) -> WaveView { WaveView() }

    func updateNSView(_ view: WaveView, context: Context) {
        view.fill(Rectangle().fill(.foreground), in: context.environment)
        view.moving = moving
    }

    final class WaveView: LayerMotionView {
        private static let diameter: CGFloat = 3.5
        private static let spacing: CGFloat = 3
        /// Radians a second of each dot's wave, and how far behind the one before it each dot runs.
        private static let speed = 5.0
        private static let lag = 0.9

        var moving = false {
            didSet { if moving != oldValue { needsLayout = true } }
        }

        override func layoutMotion(in bounds: CGRect, on host: CALayer) -> Motion {
            let scale = window?.backingScaleFactor ?? 2
            func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
            // Centered in the button as a row of SwiftUI circles would be, on whole pixels.
            let width = 3 * Self.diameter + 2 * Self.spacing
            let origin = CGPoint(x: pixel((bounds.width - width) / 2), y: pixel((bounds.height - Self.diameter) / 2))
            let period = 2 * Double.pi / Self.speed
            let mask = CALayer()
            for index in 0..<3 {
                let dot = LayerMotion.shape(CGPath(ellipseIn: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter), transform: nil))
                dot.bounds = CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter)
                let center = CGPoint(x: origin.x + CGFloat(index) * (Self.diameter + Self.spacing) + Self.diameter / 2,
                                     y: origin.y + Self.diameter / 2)
                dot.position = center
                dot.opacity = 0.75
                if moving {
                    func wave(_ fraction: Double) -> Double { sin(fraction * 2 * .pi - Double(index) * Self.lag) }
                    let fade = LayerMotion.keyframes("opacity", count: 60) { 0.75 + 0.25 * wave($0) }
                    let rise = LayerMotion.keyframes("position.y", count: 60) { center.y - 1.1 * wave($0) }
                    dot.add(LayerMotion.repeating(fade, period: period, on: host), forKey: "fade")
                    dot.add(LayerMotion.repeating(rise, period: period, on: host), forKey: "rise")
                }
                mask.addSublayer(dot)
            }
            return Motion(outer: mask)
        }
    }
}

struct ApprovalCard: View {
    @Environment(DesktopStore.self) private var store
    let prompt: ApprovalPrompt
    var compact = false
    @State private var confirmingRule = false

    var body: some View {
        Group {
            if let review = prompt.review {
                HStack {
                    Label("Parent review · \(review.slot)", systemImage: "person.2")
                        .font(DesktopFont.headline).lineLimit(1)
                    Spacer()
                    Button("Take over") { store.takeOver(prompt) }
                        .help("Review this request yourself")
                }
            } else if let form = prompt.form {
                // Keep the question above the caret in short windows. Deriving this cap
                // from the field's own measured height can make it oscillate as it grows.
                AgentQuestionCard(prompt: prompt, form: form, answerLines: compact ? 2 : 4).id(form.index)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label(prompt.title, systemImage: "hand.raised").font(DesktopFont.headline)
                    if !prompt.detail.isEmpty {
                        ViewThatFits(in: .vertical) {
                            detail.fixedSize(horizontal: false, vertical: true)
                            ScrollView { detail }
                        }.frame(minHeight: 18, maxHeight: compact ? 90 : 190, alignment: .topLeading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ViewThatFits(in: .horizontal) {
                        buttons(prompt.choices).fixedSize()
                        buttons(prompt.choices).controlSize(.small).fixedSize()
                        VStack(alignment: .trailing, spacing: 5) {
                            buttons(Array(prompt.choices.prefix(2)))
                            buttons(Array(prompt.choices.dropFirst(2)))
                        }.controlSize(.small)
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }.padding(12).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(PanelColor.line) }
            .sheet(isPresented: $confirmingRule) {
                let message = "This applies the permission rules suggested by \(prompt.harness.title). They may allow future actions without asking. Choose Allow once to approve only this request."
                ActionDialog(title: "Allow future requests?", message: message) {
                    Button("Cancel") { confirmingRule = false }.keyboardShortcut(.cancelAction)
                    Button("Allow and apply") {
                        confirmingRule = false
                        store.answer(prompt.id, choice: "acceptForSession")
                    }
                }
            }
    }

    private func buttons(_ choices: [String]) -> some View {
        HStack {
            ForEach(choices, id: \.self) { choice in
                Button(choiceLabel(choice)) {
                    if choice == "acceptForSession" && prompt.harness.bridged {
                        confirmingRule = true
                    } else {
                        store.answer(prompt.id, choice: choice)
                    }
                }
            }
        }
    }

    private var detail: some View {
        Text(prompt.detail).textSelection(.enabled).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choiceLabel(_ value: String) -> String {
        switch value {
        case "accept": "Allow once"
        case "acceptForSession":
            switch prompt.harness {
            case .codex: "Allow for session"
            case .claude: "Apply rules…"
            case .antigravity: "Always allow…"
            }
        case "decline": "Decline"
        case "cancel": "Stop turn"
        default: value.capitalized
        }
    }
}
