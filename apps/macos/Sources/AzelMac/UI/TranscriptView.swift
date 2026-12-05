import AppKit
import SwiftUI

struct TranscriptView: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @State private var atBottom = true
    private let bottom = "transcript-bottom"

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if store.messages.isEmpty && store.loading {
                        TranscriptPlaceholder()
                    } else {
                        TranscriptRows(messages: store.messages, cwd: store.cwd)
                    }
                    if store.busy && !(store.messages.isEmpty && store.loading) {
                        ActiveTranscriptLabel(title: store.selected.flatMap { store.threadStates[$0.id]?.activeLabel } ?? "Working")
                    }
                    Color.clear.frame(height: 1).id(bottom)
                }
                .padding(.horizontal, 24).padding(.vertical, 16)
                .frame(maxWidth: 784).frame(maxWidth: .infinity)
                .background(TrackScrollPosition(atBottom: $atBottom, follows: prefs.followReplies))
            }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 14)
                    Rectangle()
                }
            }
            .overlay(alignment: .bottom) {
                if !atBottom {
                    Button {
                        atBottom = true
                        reader.scrollTo(bottom, anchor: .bottom)
                    } label: {
                        JumpToLatestMark(working: store.busy)
                    }.buttonStyle(.plain).azelHelp("Jump to latest message").accessibilityLabel("Jump to latest message")
                }
            }
            .onChange(of: store.selected?.id, initial: true) { _, _ in
                atBottom = true
                DispatchQueue.main.async { reader.scrollTo(bottom, anchor: .bottom) }
            }
            .onChange(of: store.loading) { _, loading in if !loading && atBottom { reader.scrollTo(bottom, anchor: .bottom) } }
            .onChange(of: store.busy) { _, _ in
                if prefs.followReplies && atBottom { reader.scrollTo(bottom, anchor: .bottom) }
            }
            .onChange(of: store.messages.last) { _, _ in
                if prefs.followReplies && atBottom { reader.scrollTo(bottom, anchor: .bottom) }
            }
        }
    }
}

struct TranscriptPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Capsule().frame(maxWidth: 300)
            Capsule().frame(maxWidth: 260)
        }
        .foregroundStyle(PanelColor.ink.opacity(0.065))
        .frame(height: 28)
        .frame(maxWidth: 736, alignment: .leading)
        .padding(.top, 44)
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

/// Only user scrolling detaches the transcript from its newest message.
private struct TrackScrollPosition: NSViewRepresentable {
    @Binding var atBottom: Bool
    let follows: Bool
    final class Probe: NSView {
        var moved: ((Bool) -> Void)?
        var follows = true
        weak var observed: NSScrollView?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); observe() }
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); observe() }
        private func observe() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let scroll = self.enclosingScrollView
                guard self.observed !== scroll else { return }
                NotificationCenter.default.removeObserver(self)
                self.observed = scroll
                if let scroll {
                    scroll.contentView.postsBoundsChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(self.viewportChanged),
                                                           name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                    if let doc = scroll.documentView {
                        doc.postsFrameChangedNotifications = true
                        NotificationCenter.default.addObserver(self, selector: #selector(self.viewportChanged),
                                                               name: NSView.frameDidChangeNotification, object: doc)
                    }
                    NotificationCenter.default.addObserver(self, selector: #selector(self.scrolled),
                                                           name: NSScrollView.didLiveScrollNotification, object: scroll)
                    NotificationCenter.default.addObserver(self, selector: #selector(self.scrolled),
                                                           name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                }
            }
        }
        @objc private func viewportChanged() {
            let event = NSApp.currentEvent
            let navigating = event?.type == .keyDown && [115, 116, 119, 121, 125, 126].contains(event?.keyCode)
            if !follows || event?.type == .leftMouseDragged || navigating {
                DispatchQueue.main.async { [weak self] in self?.scrolled() }
            }
        }

        @objc private func scrolled() {
            guard let scroll = observed, let doc = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let distance = doc.isFlipped ? doc.bounds.maxY - visible.maxY : visible.minY - doc.bounds.minY
            moved?(distance < 50)
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.follows = follows
        view.moved = { nearBottom in if atBottom != nearBottom { atBottom = nearBottom } }
    }
}

struct ApprovalCard: View {
    @EnvironmentObject private var store: DesktopStore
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
