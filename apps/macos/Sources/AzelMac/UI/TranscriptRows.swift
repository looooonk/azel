import AppKit
import SwiftUI

struct TranscriptRows: View {
    let messages: [ChatMessage]
    let cwd: String

    var body: some View {
        ForEach(TranscriptRow.group(messages)) { row in
            switch row {
            case .message(let item): MessageBubble(message: item, cwd: cwd)
            case .activity(let calls): ToolGroup(calls: calls)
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
    @State private var copyMenu = false

    var body: some View {
        Group {
            switch message.role {
            case .user:
                HStack {
                    Spacer(minLength: 40)
                    TranscriptMarkdown(text: message.text, cwd: cwd)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 17))
                }.accessibilityLabel("You: \(message.text)")
            case .assistant:
                TranscriptMarkdown(text: message.text, cwd: cwd)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .separator:
                HStack(spacing: 10) {
                    Rectangle().fill(PanelColor.line).frame(height: 1)
                    if !message.text.isEmpty {
                        Text(verbatim: message.text).font(DesktopFont.caption).foregroundStyle(.secondary)
                            .fixedSize()
                        Rectangle().fill(PanelColor.line).frame(height: 1)
                    }
                }.accessibilityLabel(message.text.isEmpty ? "End of turn" : message.text)
            case .system:
                Text(verbatim: message.text).font(DesktopFont.callout).foregroundStyle(.secondary).textSelection(.enabled)
            case .tool: EmptyView()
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

private struct ToolGroup: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.desktopMotion) private var motion
    let calls: [ChatMessage]
    @State private var expanded: Bool?
    @State private var hovering = false

    private var isExpanded: Bool { expanded ?? prefs.expandedTools }
    private var title: String {
        if calls.count == 1 { return calls[0].activityTitle }
        var kinds: [ToolKind] = []
        for call in calls where !kinds.contains(call.toolKind) { kinds.append(call.toolKind) }
        return kinds.enumerated().map { index, kind in
            index == 0 ? kind.summary : kind.summary.lowercased()
        }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(motion) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: calls[0].toolKind.symbol).frame(width: 14)
                    Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(hovering ? .primary : .secondary)
            .onHover { hovering = $0 }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("\(calls.count) tool calls")

            if isExpanded {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(calls) { call in
                        ToolDetailRow(call: call)
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(PanelColor.line).frame(width: 1) }
                .padding(.leading, 6)
            }
        }.font(prefs.conversationTypeface.font(size: max(11, prefs.textSize - 2)))
    }
}

private extension ChatMessage {
    var activityTitle: String {
        switch toolKind {
        case .image where title == "View image": return "Viewed an image"
        case .command, .read, .edit, .list, .search: return title
        default: return title.isEmpty ? toolKind.summary : title
        }
    }
}

private struct ToolDetailRow: View {
    let call: ChatMessage
    @State private var details = false

    var body: some View {
        let title = call.title.isEmpty ? call.toolKind.summary : call.title
        let preview = [.web, .image, .agent].contains(call.toolKind) && !call.text.isEmpty
            ? title + " · " + call.text : title
        Button {
            details.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: call.toolKind.symbol).frame(width: 14)
                Text(verbatim: preview.split(whereSeparator: \.isNewline).joined(separator: " "))
                    .lineLimit(1).truncationMode(.tail)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
        .popover(isPresented: $details) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: title).font(DesktopFont.headline)
                    if !call.text.isEmpty {
                        Text(verbatim: call.text).font(.system(size: 12, design: .monospaced))
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.frame(width: 400, height: 210)
        }
    }
}
