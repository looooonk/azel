import AppKit
import SwiftUI

struct TranscriptRows: View {
    let turns: [TranscriptTurn]
    let cwd: String
    /// The layout the turns are in. With a window in the environment, only the turns it chooses lay out.
    var layout: TranscriptWindow.Layout?
    @Environment(\.transcriptWindow) private var window

    var body: some View {
        let standIns = layout.flatMap { layout in window?.standIns(for: turns, in: layout) } ?? [:]
        ForEach(turns) { turn in
            TurnSlot(turn: turn, cwd: cwd, layout: layout, standIn: standIns[turn.id])
        }
    }
}

/// A turn's rows, or the room they take while they do not lay out.
private struct TurnSlot: View {
    let turn: TranscriptTurn
    let cwd: String
    let layout: TranscriptWindow.Layout?
    let standIn: CGFloat?
    @Environment(\.transcriptWindow) private var window

    var body: some View {
        Group {
            if let standIn {
                Color.clear.frame(height: standIn)
            } else {
                VStack(alignment: .leading, spacing: 18) { TurnRows(turn: turn, cwd: cwd) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if let layout { window?.record(turn.id, height: height, in: layout) }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
            anchors[TranscriptReadingID(message: turn.id, block: -1)] = anchor
        }
    }
}

extension TranscriptRows {
    /// Rows for `messages`, split into turns afresh.
    init(messages: [ChatMessage], cwd: String) {
        self.init(turns: TranscriptTurn.partition(messages), cwd: cwd)
    }
}

/// A turn of the conversation, or one part of it.
struct TranscriptTurn: Identifiable, Equatable {
    var id: String { messages.first?.id ?? ending?.id ?? "" }
    let messages: [ChatMessage]
    /// The end of the turn, on its last part.
    let ending: ChatMessage?
    /// The reply that finished the turn, which an earlier part holds when the turn ends on a request.
    let finalReply: String?

    /// Splits `items` into turns, keeping each of `previous` that has not changed.
    ///
    /// A kept turn shares its storage, so SwiftUI finds it unchanged at once and skips its rows. Comparing
    /// every message of a long chat on each streamed update otherwise took most of the update.
    static func partition(_ items: [ChatMessage], splittingAtRequests split: Bool = false, reusing previous: [Self]) -> [Self] {
        var turns = partition(items, splittingAtRequests: split)
        for index in turns.indices where index < previous.count && previous[index] == turns[index] {
            turns[index] = previous[index]
        }
        return turns
    }

    /// Splits `items` into turns, and with `split`, each turn again before every later request in it.
    ///
    /// A long task the user steered holds hundreds of rows. Split, only its parts near the viewport lay out,
    /// and only its last part changes as it streams.
    static func partition(_ items: [ChatMessage], splittingAtRequests split: Bool = false) -> [Self] {
        var turns: [Self] = [], current: [ChatMessage] = []
        func close(_ ending: ChatMessage?) {
            let reply = ending == nil ? nil : current.last { $0.role == .assistant }?.id
            var start = current.startIndex
            if split {
                for index in current.indices.dropFirst() where current[index].role == .user {
                    turns.append(Self(messages: Array(current[start..<index]), ending: nil, finalReply: reply))
                    start = index
                }
            }
            turns.append(Self(messages: Array(current[start...]), ending: ending, finalReply: reply))
            current = []
        }
        for item in items {
            if item.role == .separator { close(item) } else { current.append(item) }
        }
        if !current.isEmpty { close(nil) }
        return turns
    }
}

private struct TurnRows: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding
    let turn: TranscriptTurn
    let cwd: String
    @State private var showWork = false

    var body: some View {
        let messages = turn.messages
        let lastReply = messages.lastIndex { $0.role == .assistant }
        let workStart = (messages.lastIndex { $0.role == .user }).map { $0 + 1 } ?? 0
        if let end = turn.ending, let lastReply, workStart <= lastReply,
           end.text.hasPrefix("Took ") {
            rows(Array(messages.prefix(workStart)))
            let earlier = Array(messages[workStart..<lastReply])
            VStack(alignment: .leading, spacing: 0) {
                if earlier.isEmpty {
                    Text("Worked for " + end.text.dropFirst(5)).font(DesktopFont.callout).foregroundStyle(.secondary)
                } else {
                    Button {
                        folding?.hold()
                        withAnimation(motion) { showWork.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Worked for " + end.text.dropFirst(5))
                            Image(systemName: showWork ? "chevron.down" : "chevron.forward").font(.system(size: 9))
                        }
                    }.buttonStyle(.plain).font(DesktopFont.callout).foregroundStyle(.secondary)
                        .accessibilityValue(showWork ? "Expanded" : "Collapsed")
                }
                DisclosureSlot {
                    if showWork {
                        VStack(alignment: .leading, spacing: 8) { rows(earlier) }.padding(.top, 8)
                    }
                }
                let outputs = earlier.flatMap { call in
                    call.assets.filter { $0.generatedImage || (call.toolKind == .edit && $0.isOutputDocument(cwd: cwd)) }
                }
                MessageBubble(message: messages[lastReply], cwd: cwd, lastReply: true, turnAssets: outputs).padding(.top, 8)
            }
            rows(Array(messages.dropFirst(lastReply + 1)))
            rows([end])
        } else {
            rows(messages)
            if let end = turn.ending { rows([end]) }
        }
    }

    private func rows(_ items: [ChatMessage]) -> some View {
        ForEach(TranscriptRow.group(items)) { row in
            switch row {
            case .message(let item):
                MessageBubble(message: item, cwd: cwd, lastReply: item.id == turn.finalReply)
            case .activity(let calls): ToolGroup(calls: calls, cwd: cwd)
            }
        }
    }
}

enum TranscriptRow: Identifiable, Equatable {
    case message(ChatMessage)
    case activity([ChatMessage])

    var id: String {
        switch self {
        case .message(let item): item.id
        case .activity(let calls): calls[0].id
        }
    }

    static func group(_ messages: [ChatMessage]) -> [Self] {
        var rows: [Self] = []
        var calls: [ChatMessage] = []
        for message in messages {
            if message.role == .tool {
                // A rendered image gallery or an agent lifecycle event interrupts the raw
                // tool sequence. Adjacent photos and same-phase agent updates each share a row.
                if let previous = calls.last, previous.isAgentUpdate != message.isAgentUpdate ||
                    previous.hasImageOutput != message.hasImageOutput ||
                    (message.isAgentUpdate && message.title != previous.title) {
                    rows.append(.activity(calls)); calls = []
                }
                calls.append(message)
            } else {
                if !calls.isEmpty { rows.append(.activity(calls)); calls = [] }
                rows.append(.message(message))
            }
        }
        if !calls.isEmpty { rows.append(.activity(calls)) }
        return rows
    }
}

private struct MessageBubble: View {
    let message: ChatMessage
    let cwd: String
    let lastReply: Bool
    var turnAssets: [TranscriptAsset] = []
    @State private var copyMenu = false
    @State private var expanded = false
    @State private var hoveringUser = false
    @State private var textHeight: CGFloat = 0
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding

    private static func timestamp(_ date: Date) -> String {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day ?? 0
        let day: String
        switch days {
        case 0: day = "Today"
        case 1: day = "Yesterday"
        case 2...6: day = date.formatted(.dateTime.weekday(.wide))
        default: day = date.formatted(.dateTime.month(.abbreviated).day().year())
        }
        return day + " " + date.formatted(.dateTime.hour().minute())
    }

    var body: some View {
        Group {
            switch message.role {
            case .user:
                HStack {
                    Spacer(minLength: 40)
                    VStack(alignment: .trailing, spacing: 0) {
                        VStack(alignment: .trailing, spacing: 8) {
                            let images = message.assets.filter { $0.isImage(cwd: cwd) }
                            if !images.isEmpty { UserImageAttachments(images: images, cwd: cwd) }
                            let files = message.assets.filter { !$0.isImage(cwd: cwd) }
                            if !files.isEmpty { AssetCards(assets: files, cwd: cwd) }
                            if !message.text.isEmpty { userTextBubble }
                        }
                        if message.sentAt != nil || !message.text.isEmpty {
                            HStack(spacing: 5) {
                                if let date = message.sentAt {
                                    Text(Self.timestamp(date)).font(DesktopFont.caption)
                                }
                                if !message.text.isEmpty { CopyMessageButton(text: message.text) }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 5)
                            .opacity(hoveringUser ? 1 : 0)
                            .allowsHitTesting(hoveringUser)
                        }
                    }
                    .contentShape(Rectangle())
                    .background { MessageHoverRegion(hovering: $hoveringUser) }
                    // The turn already leaves space before the following row.
                    .padding(.bottom, message.text.isEmpty && message.sentAt == nil ? 0 : -10)
                    .frame(maxWidth: 520, alignment: .trailing)
                }
            case .assistant:
                TranscriptResponse(message: message, cwd: cwd, lastReply: lastReply, turnAssets: turnAssets)
            case .separator:
                HStack(spacing: 10) {
                    if !message.text.isEmpty {
                        Rectangle().fill(PanelColor.line).frame(width: 24, height: 1)
                        Text(verbatim: message.text).font(DesktopFont.caption).foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Rectangle().fill(PanelColor.line).frame(height: 1)
                }.accessibilityLabel(message.text.isEmpty ? "End of turn" : message.text)
            case .system:
                Text(verbatim: message.text).font(DesktopFont.callout).foregroundStyle(.secondary).textSelection(.enabled)
            case .tool: EmptyView()
            }
        }
        .environment(\.transcriptMessageID, message.id)
        .onSecondaryClick { copyMenu = true }
        .azelPopup(isPresented: $copyMenu) {
            SelectRow(title: "Copy message", symbol: "doc.on.doc") {
                copyMessageText(message.text)
                copyMenu = false
            }.padding(5).frame(width: 160)
        }
    }

    private var userTextBubble: some View {
        VStack(alignment: .leading, spacing: 5) {
            let limit: CGFloat = 220
            TranscriptMarkdown(text: message.text, cwd: cwd, preserveLineBreaks: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                .frame(maxHeight: !expanded && textHeight > limit ? limit : nil, alignment: .top)
                .clipped()
                .contentShape(Rectangle())
            if textHeight > limit {
                Button { folding?.hold(); withAnimation(motion) { expanded.toggle() } } label: {
                    HStack(spacing: 5) {
                        Text(expanded ? "Show less" : "Show more")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9))
                    }
                }.buttonStyle(.plain).font(DesktopFont.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(PanelColor.bubble, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityLabel("You: \(message.text)")
        .accessibilityAction(named: "Copy message") { copyMessageText(message.text) }
    }
}

/// Track the bubble and footer as one area, including native text and attachment views.
struct MessageHoverRegion: NSViewRepresentable {
    @Binding var hovering: Bool

    final class Region: NSView {
        var update: ((Bool) -> Void)?

        override init(frame: NSRect) {
            super.init(frame: frame)
            clipsToBounds = true
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { update?(true) }
        override func mouseExited(with event: NSEvent) { update?(false) }
    }

    func makeNSView(context: Context) -> Region { Region(frame: .zero) }
    func updateNSView(_ view: Region, context: Context) { view.update = { hovering = $0 } }
}
