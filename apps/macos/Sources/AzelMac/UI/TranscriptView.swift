import AppKit
import SwiftUI

struct TranscriptView: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @State private var atBottom = true
    @State private var indicatorReady = false
    @State private var jumpRequest = 0
    @State private var gutter = TranscriptColumn.systemGutter
    @State private var folding = TranscriptFolding()

    var body: some View {
        GeometryReader { viewport in
            transcript(TranscriptColumn(viewport: viewport.size.width, gutter: gutter))
        }
    }

    private func transcript(_ column: TranscriptColumn) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) { TranscriptContent() }
            .environment(\.transcriptFolding, folding)
            .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 35)
            .frame(width: column.width)
            .backgroundPreferenceValue(TranscriptReadingAnchors.self) { anchors in
                GeometryReader { geometry in
                    TranscriptScrollPosition(indicatorReady: $indicatorReady, gutter: $gutter, loading: store.loading, atBottom: $atBottom,
                                             follows: prefs.followReplies, working: store.busy, jumpRequest: jumpRequest, folding: folding,
                                             width: geometry.size.width, frames: anchors.mapValues { geometry[$0] })
                }
            }
            .padding(.leading, column.leading)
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
        .overlay(alignment: .bottom) {
            if !atBottom {
                Button(action: jumpToLatest) {
                    JumpToLatestMark(working: store.busy)
                }.buttonStyle(.plain).azelHelp("Jump to latest message").accessibilityLabel("Jump to latest message")
            }
        }
        .onChange(of: store.loading) { _, loading in if !loading && atBottom { jumpToLatest() } }
    }

    private func jumpToLatest() {
        atBottom = true
        jumpRequest += 1
    }
}

/// The transcript's rows. They read the store themselves, so a streamed update re-runs neither the
/// viewport's geometry reader nor the scroll position around them.
private struct TranscriptContent: View {
    @Environment(DesktopStore.self) private var store

    var body: some View {
        if store.messages.isEmpty && store.loading {
            TranscriptPlaceholder()
        } else {
            TranscriptRows(messages: store.messages, cwd: store.cwd)
        }
        if store.busy && !(store.messages.isEmpty && store.loading) {
            ActiveTranscriptLabel(title: store.activeLabel)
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
            if working {
                TimelineView(.animation(minimumInterval: 1 / 24, paused: reduceMotion || motion == nil)) { clock in
                    let moving = !reduceMotion && motion != nil
                    let phase = clock.date.timeIntervalSinceReferenceDate * 5
                    HStack(spacing: 3) {
                        ForEach(0..<3) { index in
                            let wave = moving ? sin(phase - Double(index) * 0.9) : 0
                            Circle().frame(width: 3.5, height: 3.5)
                                .opacity(0.75 + 0.25 * wave).offset(y: CGFloat(-1.1 * wave))
                        }
                    }
                }
            } else { Image(systemName: "arrow.down").font(.system(size: 12)) }
        }
        .foregroundStyle(.secondary).frame(width: 30, height: 30)
        .background(PanelColor.canvas, in: Circle())
        .overlay { Circle().strokeBorder(PanelColor.line) }
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
        .contentShape(Circle())
    }
}

struct ApprovalCard: View {
    @Environment(DesktopStore.self) private var store
    let prompt: ApprovalPrompt
    @State private var answers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(prompt.title, systemImage: "hand.raised").font(DesktopFont.headline)
            if !prompt.detail.isEmpty || !prompt.questions.isEmpty {
                ViewThatFits(in: .vertical) {
                    details.fixedSize(horizontal: false, vertical: true)
                    ScrollView { details }
                }.frame(maxHeight: 190, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                ForEach(prompt.choices, id: \.self) { choice in
                    Button(choiceLabel(choice)) { store.answer(prompt.id, choice: choice, answers: answers) }
                        .disabled(choice == "submit" && prompt.questions.contains { answers[$0.id, default: ""].isEmpty })
                }
            }
        }.padding(12).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(PanelColor.line) }
    }
    private var details: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !prompt.detail.isEmpty { Text(prompt.detail).textSelection(.enabled).foregroundStyle(.secondary) }
            ForEach(prompt.questions) { question in
                Text(question.question).fontWeight(.medium)
                let binding = Binding(get: { answers[question.id, default: ""] }, set: { answers[question.id] = $0 })
                if !question.options.isEmpty {
                    ChoiceMenu(value: binding, choices: question.options, title: { $0.isEmpty ? "Choose…" : $0 })
                        .accessibilityLabel(question.header)
                }
                if question.isSecret { SecureField("Answer", text: binding) }
                else { TextField("Answer", text: binding) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func choiceLabel(_ value: String) -> String {
        switch value {
        case "accept": "Allow once"
        case "acceptForSession": "Allow for session"
        case "decline": "Decline"
        case "cancel": "Cancel"
        case "submit": "Submit"
        default: value.capitalized
        }
    }
}
