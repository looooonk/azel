import AppKit
import SwiftUI

/// The rows of `turns`, each message and tool group a child of the enclosing stack, which adds no spacing of its own.
///
/// A lazy stack estimates the height of rows it has yet to lay out from those it has. Whole turns differ by
/// thousands of points, so scrolling up through them kept correcting the estimate by as much and threw the
/// scroll position back down. Rows of single messages keep each correction small.
struct TranscriptRows: View {
    let turns: [TranscriptTurn]
    let cwd: String
    @State private var folds = TranscriptFolds()

    var body: some View {
        let open = folds.open
        ForEach(turns.flatMap { TranscriptEntry.rows(of: $0, cwd: cwd, open: open.contains($0.id)) }) { entry in
            TranscriptEntryRow(entry: entry, cwd: cwd, folds: folds)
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
    /// A lazy stack lays out each of its children whole. A long task the user steered holds hundreds of
    /// rows, and its parts are laid out only as they come into view.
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

/// The finished turns whose work the reader opened.
@MainActor @Observable final class TranscriptFolds {
    var open: Set<String> = []
}

/// A row of the transcript: a message, a run of tool calls, or where a turn's work folds.
struct TranscriptEntry: Identifiable, Equatable {
    enum Content: Equatable {
        case row(TranscriptRow)
        /// Where the work of `turn` folds once it finishes, under how long it took. Empty while the turn runs.
        case work(turn: String, took: Substring?, hasWork: Bool, open: Bool)
    }

    let id: String
    let content: Content
    /// The space below the row.
    var gap: CGFloat = 18
    /// Whether the row belongs to work its finished turn folds, and is shown only while open.
    var folded = false
    var shown = true
    var lastReply = false
    /// What the folded work produced, shown with the reply after it.
    var outputs: [TranscriptAsset] = []

    /// The rows of `turn` in order. A finished turn folds the work before its reply under how long it took.
    ///
    /// A lazy stack keeps the row at the same position in its list where the reader saw it, so a turn has the
    /// same rows running, finished, folded and open. Removing the folded rows put the row after them where the
    /// reader was, and the reply they were reading jumped.
    static func rows(of turn: TranscriptTurn, cwd: String, open: Bool) -> [Self] {
        let messages = turn.messages
        let workStart = (messages.lastIndex { $0.role == .user }).map { $0 + 1 } ?? 0
        let reply = messages.lastIndex { $0.role == .assistant }.flatMap { $0 >= workStart ? $0 : nil }
        let took = turn.ending.flatMap { $0.text.hasPrefix("Took ") ? $0.text.dropFirst(5) : nil }
        let folds = took != nil && reply != nil
        func rows(_ items: ArraySlice<ChatMessage>) -> [Self] {
            TranscriptRow.group(Array(items)).map { row in
                var entry = Self(id: row.id, content: .row(row))
                if case .message(let item) = row { entry.lastReply = item.id == turn.finalReply }
                return entry
            }
        }
        let work = messages[workStart..<(reply ?? messages.endIndex)]
        var entries = rows(messages[..<workStart])
        entries.append(Self(id: "\(turn.id)-work", content: .work(turn: turn.id, took: folds ? took : nil, hasWork: !work.isEmpty, open: open),
                            gap: folds ? 8 : 0))
        entries += rows(work).map { row in
            guard folds else { return row }
            var entry = row
            entry.folded = true
            entry.shown = open
            entry.gap = 8
            return entry
        }
        if let reply {
            var entry = rows(messages[reply...reply])[0]
            if folds {
                entry.outputs = work.flatMap { call in
                    call.assets.filter { $0.generatedImage || (call.toolKind == .edit && $0.isOutputDocument(cwd: cwd)) }
                }
            }
            entries.append(entry)
            entries += rows(messages[(reply + 1)...])
        }
        if let end = turn.ending { entries += rows([end]) }
        return entries
    }
}

private struct TranscriptEntryRow: View {
    let entry: TranscriptEntry
    let cwd: String
    let folds: TranscriptFolds

    var body: some View {
        switch entry.content {
        case .work(let turn, let took?, let hasWork, let open):
            WorkHeader(took: took, hasWork: hasWork, open: open) {
                if folds.open.remove(turn) == nil { folds.open.insert(turn) }
            }.padding(.bottom, entry.gap).transcriptRow(entry.id)
        case .work:
            Color.clear.frame(height: 0)
        case .row(let row) where entry.folded:
            DisclosureSlot {
                if entry.shown { content(row).padding(.bottom, entry.gap).transcriptRow(entry.id) }
            }
        case .row(let row):
            content(row).padding(.bottom, entry.gap).transcriptRow(entry.id)
        }
    }

    @ViewBuilder private func content(_ row: TranscriptRow) -> some View {
        switch row {
        case .message(let item): MessageBubble(message: item, cwd: cwd, lastReply: entry.lastReply, turnAssets: entry.outputs)
        case .activity(let calls): ToolGroup(calls: calls, cwd: cwd)
        }
    }
}

/// How long a finished turn worked, which opens onto the tools and progress notes before its reply.
private struct WorkHeader: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding
    let took: Substring
    let hasWork: Bool
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        if hasWork {
            Button {
                folding?.hold()
                withAnimation(motion) { toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text("Worked for " + took)
                    Image(systemName: open ? "chevron.down" : "chevron.forward").font(.system(size: 9))
                }
            }.buttonStyle(.plain).font(DesktopFont.callout).foregroundStyle(.secondary)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
        } else {
            Text("Worked for " + took).font(DesktopFont.callout).foregroundStyle(.secondary)
        }
    }
}

private extension View {
    /// Fills the transcript's width and reports the row's bounds, which keep the reader's place as rows
    /// above it take their measured height.
    func transcriptRow(_ id: String) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
                anchors[TranscriptReadingID(message: id, block: -1)] = anchor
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
