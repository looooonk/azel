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
                    ForEach(store.messages) { message in
                        MessageBubble(message: message)
                    }
                    if store.busy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Working…").foregroundStyle(.secondary)
                        }.font(DesktopFont.callout)
                    }
                    Color.clear.frame(height: 1).id(bottom)
                }
                .padding(.horizontal, 24).padding(.vertical, 16)
                .frame(maxWidth: 784).frame(maxWidth: .infinity)
                .background(TrackScrollPosition(atBottom: $atBottom))
            }
            .overlay(alignment: .bottom) {
                if !atBottom {
                    Button {
                        atBottom = true
                        reader.scrollTo(bottom, anchor: .bottom)
                    } label: {
                        Image(systemName: "arrow.down").frame(width: 29, height: 29)
                            .background(.regularMaterial, in: Circle())
                    }.buttonStyle(.plain).azelHelp("Jump to latest message").accessibilityLabel("Jump to latest message")
                }
            }
            .onChange(of: store.selected?.id, initial: true) { _, _ in
                atBottom = true
                DispatchQueue.main.async { reader.scrollTo(bottom, anchor: .bottom) }
            }
            .onChange(of: store.loading) { _, loading in if !loading && atBottom { reader.scrollTo(bottom, anchor: .bottom) } }
            .onChange(of: store.messages.last) { _, _ in
                if prefs.followReplies && atBottom { reader.scrollTo(bottom, anchor: .bottom) }
            }
        }
    }
}

/// Only user scrolling detaches the transcript from its newest message.
private struct TrackScrollPosition: NSViewRepresentable {
    @Binding var atBottom: Bool
    final class Probe: NSView {
        var moved: ((Bool) -> Void)?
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
                    NotificationCenter.default.addObserver(self, selector: #selector(self.scrolled),
                                                           name: NSScrollView.didLiveScrollNotification, object: scroll)
                    NotificationCenter.default.addObserver(self, selector: #selector(self.scrolled),
                                                           name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                }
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
        view.moved = { nearBottom in if atBottom != nearBottom { atBottom = nearBottom } }
    }
}

private struct MessageBubble: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.colorScheme) private var colorScheme
    let message: ChatMessage
    @State private var expanded = false
    @State private var copyMenu = false
    var body: some View {
        let bodyColor: Color = colorScheme == .dark ? Color(.sRGB, white: 196.0 / 255) : .primary
        VStack(alignment: .leading, spacing: 5) {
            switch message.role {
            case .user:
                HStack {
                    Spacer(minLength: 40)
                    Text(message.text).font(prefs.conversationTypeface.font(size: prefs.textSize)).textSelection(.enabled)
                        .foregroundStyle(bodyColor)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 17))
                }.accessibilityLabel("You: \(message.text)")
            case .assistant:
                MarkdownMessage(text: message.text, size: prefs.textSize, typeface: prefs.conversationTypeface, bodyColor: bodyColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .tool, .reasoning:
                DisclosureGroup(isExpanded: $expanded) {
                    let size = message.role == .tool ? max(11, prefs.textSize - 2) : 13
                    Text(message.text).font(prefs.conversationTypeface.font(size: size))
                        .textSelection(.enabled).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                } label: {
                    Label(message.title.isEmpty ? (message.role == .tool ? "Tool activity" : "Thinking") : message.title,
                          systemImage: message.role == .tool ? "terminal" : "ellipsis.bubble")
                        .lineLimit(2).foregroundStyle(.secondary)
                }
                .onAppear { expanded = prefs.expandedTools }
            case .system:
                Text(message.text).font(DesktopFont.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .onSecondaryClick { copyMenu = true }
        .azelPopup(isPresented: $copyMenu) {
            SelectRow(title: "Copy message", symbol: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.text, forType: .string)
                copyMenu = false
            }.padding(5).frame(width: 160)
        }
    }
}

private struct MarkdownMessage: View {
    let text: String
    let size: CGFloat
    let typeface: ConversationTypeface
    let bodyColor: Color

    // Preserve code and paragraph breaks while allowing native selection and link handling.
    private struct Block {
        var text: String
        var code: Bool
        var language: String
    }
    private var blocks: [Block] {
        var result: [Block] = []
        var lines: [String] = []
        var fence: String?
        var language = ""
        func flush() {
            if !lines.isEmpty {
                result.append(Block(text: lines.joined(separator: "\n"), code: fence != nil, language: language))
                lines.removeAll(keepingCapacity: true)
            }
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed == marker { flush(); fence = nil; language = "" }
                else { lines.append(line) }
            } else if trimmed.hasPrefix("\u{60}\u{60}\u{60}") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = String(trimmed.prefix(while: { $0 == trimmed.first }))
                fence = marker
                language = String(trimmed.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.isEmpty { flush() }
            else { lines.append(line) }
        }
        flush()
        return result
    }

    private func inlineMarkdown(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var text = try? AttributedString(markdown: source, options: options) else { return AttributedString(source) }
        if typeface == .openSans || typeface == .satoshi {
            // SwiftUI otherwise replaces the chosen typeface with Menlo for inline code.
            for (intent, range) in text.runs[\.inlinePresentationIntent] {
                if let intent, intent.contains(.code) {
                    text[range].inlinePresentationIntent = intent.subtracting(.code)
                    text[range].backgroundColor = PanelColor.strip
                }
            }
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if block.code {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(block.language.isEmpty ? "Code" : block.language).font(DesktopFont.caption).foregroundStyle(.secondary)
                            Spacer()
                            SymbolButton(title: "Copy code", symbol: "doc.on.doc", side: 21) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(block.text, forType: .string)
                            }
                        }
                        Text(verbatim: block.text).font(typeface.font(size: max(11, size - 2)))
                            .foregroundStyle(bodyColor)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                } else {
                    let headingCount = block.text.prefix(while: { $0 == "#" }).count
                    let heading = (1...6).contains(headingCount) && block.text.dropFirst(headingCount).first == " " && !block.text.contains("\n")
                    let source = heading ? String(block.text.dropFirst(headingCount + 1)) : block.text
                    Text(inlineMarkdown(source))
                        .font(typeface.font(size: heading ? size + 2 : size, weight: heading ? .semibold : .regular))
                        .foregroundStyle(heading ? Color.primary : bodyColor)
                        .textSelection(.enabled).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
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
