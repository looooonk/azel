import AppKit
import SwiftUI

struct TranscriptRows: View {
    let turns: [TranscriptTurn]
    let cwd: String
    /// The layout the turns are in. With a window in the environment, only the turns it chooses lay out.
    var layout: TranscriptWindow.Layout?
    @Environment(\.transcriptWindow) private var window

    /// The space between turns, which the stack the rows sit in also leaves.
    static let turnSpacing: CGFloat = 18

    var body: some View {
        if let layout, let window {
            PositionedTurns(entries: window.entries(for: turns, in: layout), cwd: cwd, layout: layout,
                            bookmark: window.bookmark, height: window.viewportHeight).equatable()
        } else {
            ForEach(turns) { turn in TurnSlot(turn: turn, cwd: cwd, layout: nil) }
        }
    }
}

/// When the reader has scrolled away, appending words to a reply often
/// leaves even its spacer unchanged. Skip reconciling the visible rows.
private struct PositionedTurns: View, Equatable {
    let entries: [TranscriptSections.Entry]
    let cwd: String
    let layout: TranscriptWindow.Layout
    let bookmark: TranscriptStack.Bookmark?
    let height: CGFloat

    var body: some View {
        TranscriptStack(spacing: TranscriptRows.turnSpacing, viewportHeight: height) {
            ForEach(entries) { entry in
                switch entry {
                case .turn(let key, let turn):
                    let row = bookmark.flatMap { $0.id == turn.id ? TranscriptStack.Row.held($0.offset) : nil }
                    TurnSlot(turn: turn, cwd: cwd, layout: layout, slot: key)
                        .layoutValue(key: TranscriptStack.Row.self, value: row ?? .turn)
                case .spacer(let spacer):
                    Color.clear
                        .layoutValue(key: TranscriptStack.Row.self, value: .spacer(spacer.height))
                        .anchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) {
                            [.slot(spacer.slots[0].id): .init(bounds: $0, spacer: spacer)]
                        }
                }
            }
        }
    }
}

private struct TurnSlot: View {
    let turn: TranscriptTurn
    let cwd: String
    let layout: TranscriptWindow.Layout?
    var slot: TranscriptSections.Entry.ID?
    @Environment(\.transcriptWindow) private var window

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if case .progress = slot, let note = turn.messages.last {
                // The tool header and progress note can reuse their layouts
                // independently. Disclosure and selection still follow IDs.
                ToolGroup(calls: Array(turn.messages.dropLast()), cwd: cwd, layout: layout)
                MessageBubble(message: note, cwd: cwd, lastReply: note.id == turn.finalReply)
            } else {
                TurnRows(turn: turn, cwd: cwd, layout: layout)
            }
        }
        .environment(\.markdownLayout, turn.mayWindowMarkdown ? layout : nil)
        .recordHeight(of: turn.id, revision: turn.revision, layout: layout, in: window)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
            anchors[.slot(turn.id)] = .init(bounds: anchor)
        }
    }
}

/// A run of a finished turn's unfolded work, or the room it takes while it does not lay out.
///
/// A turn an agent worked on for hours folds thousands of rows. Unfolded, only the runs near the viewport lay out.
private struct WorkChunk: View {
    let messages: [ChatMessage]
    let cwd: String
    let finalReply: String?
    /// How far below the top of the work the run is estimated to start.
    let offset: CGFloat
    let layout: TranscriptWindow.Layout
    let window: TranscriptWindow
    let revision: TranscriptTurn.Revision

    private var id: String { TranscriptWindow.workID(messages[0].id) }

    var body: some View {
        Group {
            if let standIn = window.standIn(forRun: id, startingAt: offset, height: {
                window.height(ofWork: messages, revision: revision, in: layout)
            }) {
                Color.clear.frame(height: standIn)
            } else {
                VStack(alignment: .leading, spacing: TranscriptWindow.workSpacing) {
                    RowList(messages: messages, cwd: cwd, finalReply: finalReply, layout: layout)
                }
                .recordHeight(of: id, revision: revision, layout: layout, in: window)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
            anchors[.work(id)] = .init(bounds: anchor)
        }
    }
}

extension TranscriptRows {
    /// Rows for `messages`, split into turns afresh.
    init(messages: [ChatMessage], cwd: String) {
        self.init(turns: TranscriptTurn.partition(messages), cwd: cwd)
    }
}

private struct TurnRows: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.foldingHold) private var folding
    @Environment(\.transcriptWindow) private var window
    let turn: TranscriptTurn
    let cwd: String
    var layout: TranscriptWindow.Layout?
    var disclosure = TranscriptDisclosure()

    var body: some View {
        let messages = turn.messages
        if let end = turn.ending, let (workStart, lastReply) = turn.fold {
            let showWork = disclosure.isOpen(.work(turn.id))
            let duration = end.workDuration
            // Give the ordinary request and separator stable positions.
            // Lists with other rows still reconcile by message ID.
            if workStart == 1 && messages[0].role == .user {
                MessageBubble(message: messages[0], cwd: cwd, lastReply: false)
            } else { rows(Array(messages.prefix(workStart))) }
            let earlier = Array(messages[workStart..<lastReply])
            VStack(alignment: .leading, spacing: 0) {
                if earlier.isEmpty {
                    Text("Worked for " + duration).font(DesktopFont.callout).foregroundStyle(.secondary)
                } else {
                    Button {
                        folding?.hold()
                        withAnimation(motion) { disclosure.set(.work(turn.id), open: !showWork) }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Worked for " + duration)
                            Image(systemName: showWork ? "chevron.down" : "chevron.forward").font(.system(size: 9))
                        }
                    }.buttonStyle(ClickButtonStyle()).font(DesktopFont.callout).foregroundStyle(.secondary)
                        .accessibilityValue(showWork ? "Expanded" : "Collapsed")
                }
                DisclosureSlot {
                    if showWork {
                        VStack(alignment: .leading, spacing: TranscriptWindow.workSpacing) { work(earlier) }
                            .id(turn.id).padding(.top, 8)
                    }
                }
                let outputs = earlier.flatMap { call in
                    call.assets.filter { $0.generatedImage || (call.toolKind == .edit && $0.isOutputDocument(cwd: cwd)) }
                }
                MessageBubble(message: messages[lastReply], cwd: cwd, lastReply: true, turnAssets: outputs).padding(.top, 8)
            }
            rows(Array(messages.dropFirst(lastReply + 1)))
            MessageBubble(message: end, cwd: cwd, lastReply: false)
        } else {
            rows(messages)
            if let end = turn.ending { rows([end]) }
        }
    }

    private func rows(_ items: [ChatMessage]) -> RowList {
        RowList(messages: items, cwd: cwd, finalReply: turn.finalReply, layout: layout)
    }

    /// The unfolded work's rows. With a window, long work lays out in runs, each only while near the viewport.
    @ViewBuilder private func work(_ items: [ChatMessage]) -> some View {
        let runs = TranscriptRow.runs(items)
        if let window, let layout, runs.count > 1 {
            var offset: CGFloat = 0
            let chunks = runs.map { run in
                let messages = Array(items[run])
                defer {
                    let height = window.height(ofWork: messages, revision: turn.revision, in: layout)
                    offset += height + TranscriptWindow.workSpacing
                }
                return (id: messages[0].id, messages: messages, offset: offset)
            }
            ForEach(chunks, id: \.id) { chunk in
                WorkChunk(messages: chunk.messages, cwd: cwd, finalReply: turn.finalReply,
                          offset: chunk.offset, layout: layout, window: window, revision: turn.revision)
            }
        } else {
            rows(items)
        }
    }
}

/// Messages as transcript rows, with each run of tool calls in one row.
private struct RowList: View {
    let messages: [ChatMessage]
    let cwd: String
    /// The reply that finished the messages' turn, which shows the reply's actions.
    let finalReply: String?
    let layout: TranscriptWindow.Layout?

    var body: some View {
        ForEach(TranscriptRow.group(messages)) { row in
            switch row {
            case .message(let item):
                MessageBubble(message: item, cwd: cwd, lastReply: item.id == finalReply)
            case .activity(let calls): ToolGroup(calls: calls, cwd: cwd, layout: layout)
            }
        }
    }
}

private struct MessageBubble: View {
    let message: ChatMessage
    let cwd: String
    let lastReply: Bool
    var turnAssets: [TranscriptAsset] = []
    @State private var copyMenu: String?
    var disclosure = TranscriptDisclosure()
    @Environment(\.turnActions) private var actions
    @State private var hoveringUser = false
    @State private var tall: String?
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
                            let (images, files) = message.attachments(cwd: cwd)
                            if !images.isEmpty { UserImageAttachments(images: images, cwd: cwd).id(message.id) }
                            if !files.isEmpty { AssetCards(assets: files, cwd: cwd).id(message.id) }
                            if !message.text.isEmpty { userTextBubble }
                        }
                        if message.sentAt != nil || !message.text.isEmpty || actions != nil {
                            HStack(spacing: 5) {
                                if let date = message.sentAt {
                                    Text(Self.timestamp(date)).font(DesktopFont.caption)
                                }
                                if hoveringUser, let actions, let edit = actions.editTarget(message) {
                                    SymbolButton(title: "Edit message", symbol: "pencil", side: 23) {
                                        actions.editingPrompt = edit
                                    }
                                }
                                if !message.text.isEmpty { CopyMessageButton(text: message.text, messageID: message.id) }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 5)
                            .opacity(hoveringUser ? 1 : 0)
                            .allowsHitTesting(hoveringUser)
                        }
                    }
                    .contentShape(Rectangle())
                    .background { MessageHoverRegion(hovering: $hoveringUser) }
                    .onChange(of: message.id) { hoveringUser = false }
                    // The turn already leaves space before the following row.
                    .padding(.bottom, message.text.isEmpty && message.sentAt == nil ? 0 : -10)
                    .frame(maxWidth: TranscriptMarkdown.requestWidth, alignment: .trailing)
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
                    if let actions, let turn = message.finishedTurnID {
                        SymbolButton(title: "Fork from this turn", symbol: "arrow.triangle.branch", side: 23) {
                            Task {
                                do { try await actions.fork(after: turn) }
                                catch { actions.notice = error.localizedDescription }
                            }
                        }
                        .foregroundStyle(.secondary)
                        .disabled(actions.loading || !actions.canChangeChat)
                        .frame(height: 14)
                    }
                }.accessibilityElement(children: .contain)
                    .accessibilityLabel(message.text.isEmpty ? "End of turn" : message.text)
            case .system:
                Text(verbatim: message.text).font(DesktopFont.callout).foregroundStyle(.secondary).textSelection(.enabled)
            case .tool: EmptyView()
            }
        }
        .onChange(of: message.id) { copyMenu = nil }
        .onSecondaryClick { copyMenu = message.id }
        .azelPopup(isPresented: Binding(get: { copyMenu == message.id }, set: { copyMenu = $0 ? message.id : nil })) {
            SelectRow(title: "Copy message", symbol: "doc.on.doc") {
                copyMessageText(message.text)
                copyMenu = nil
            }.padding(5).frame(width: 160)
        }
    }

    private var userTextBubble: some View {
        VStack(alignment: .leading, spacing: 5) {
            let limit = TranscriptMarkdown.requestHeight
            let expanded = disclosure.isOpen(.request(message.id))
            TranscriptMarkdown(text: message.text, cwd: cwd, preserveLineBreaks: true, collapsedRequest: !expanded)
                .environment(\.transcriptMessageID, message.id)
                .onGeometryChange(for: String?.self) { [id = message.id] in
                    $0.size.height > limit ? id : nil
                } action: { tall = $0 }
                .frame(maxHeight: !expanded && tall == message.id ? limit : nil, alignment: .top)
                .clipped()
                .contentShape(Rectangle())
            if tall == message.id {
                Button {
                    folding?.hold()
                    withAnimation(motion) { disclosure.set(.request(message.id), open: !expanded) }
                } label: {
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

private extension ChatMessage {
    /// The message's images and its other files. Telling them apart can parse a URL, so each asset is checked once.
    func attachments(cwd: String) -> (images: [TranscriptAsset], files: [TranscriptAsset]) {
        var images: [TranscriptAsset] = [], files: [TranscriptAsset] = []
        for asset in assets {
            if asset.isImage(cwd: cwd) { images.append(asset) } else { files.append(asset) }
        }
        return (images, files)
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
