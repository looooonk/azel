import SwiftUI

/// Messages queued with Tab, above the composer. Each can be edited or removed
/// while it waits, and sent when a stopped turn left it behind.
struct ComposerQueue: View {
    @Environment(DesktopStore.self) private var store
    @State private var editing: String?
    @State private var text = ""
    @FocusState private var focused: Bool
    var visibleRows = 4
    private static let rowHeight: CGFloat = 24

    private var listHeight: CGFloat {
        if visibleRows == 1, editing != nil { return 42 }
        return CGFloat(visibleRows) * Self.rowHeight
    }

    var body: some View {
        Group {
            if store.queue.count > visibleRows {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) { rows(proxy) }.frame(height: listHeight)
                }
            } else { rows(nil) }
        }
        .font(DesktopFont.font(size: 12))
        .padding(.horizontal, 7).padding(.top, 4).padding(.bottom, 10)
        .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .padding(.horizontal, 13)
        .onChange(of: store.queue.map(\.id)) { _, ids in
            // The message was sent or removed while it was being edited.
            if let editing, !ids.contains(editing) { self.editing = nil }
        }
    }

    private func rows(_ proxy: ScrollViewProxy?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(store.queue) { message in
                if editing == message.id {
                    editor(message)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                            proxy?.scrollTo(message.id)
                        }
                } else { row(message) }
            }
        }
    }

    private func row(_ message: QueuedMessage) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(message.text.isEmpty ? "Attachment" : message.text.replacingOccurrences(of: "\n", with: " "))
                .lineLimit(1).truncationMode(.tail)
            if !message.attachments.isEmpty {
                Label("\(message.attachments.count)", systemImage: "paperclip").foregroundStyle(.secondary).fixedSize()
                    .accessibilityLabel("\(message.attachments.count) attachments")
            }
            Spacer(minLength: 4)
            if !store.busy {
                SymbolButton(title: "Send queued message", symbol: "arrow.up.circle", side: 22) { store.startQueued(message) }
                    .imageScale(.small).foregroundStyle(.secondary).disabled(store.loading || store.sending || store.submitting)
            }
            SymbolButton(title: "Edit queued message", symbol: "pencil", side: 22) {
                text = message.text
                editing = message.id
            }.imageScale(.small).foregroundStyle(.secondary)
            SymbolButton(title: "Remove queued message", symbol: "xmark", side: 22) { store.cancelQueued(message) }
                .imageScale(.small).foregroundStyle(.secondary)
        }
        .padding(.leading, 3).frame(height: Self.rowHeight)
        .accessibilityElement(children: .contain).accessibilityLabel("Queued message")
    }

    private func editor(_ message: QueuedMessage) -> some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message.attachments.isEmpty
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Queued message", text: $text, axis: .vertical)
                // If the field grows during a paste, AppKit scrolls the insertion
                // point into the old bounds and then leaves it out of view.
                .textFieldStyle(.plain)
                .lineLimit(visibleRows == 1 ? 2 : 4, reservesSpace: true)
                .focused($focused)
                .onSubmit { if !empty { save(message) } }
                .onExitCommand { editing = nil }
                .onAppear { focused = true }
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(PanelColor.hover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.vertical, 2)
            SymbolButton(title: "Cancel editing", symbol: "arrow.uturn.backward", side: 22) { editing = nil }
                .imageScale(.small).foregroundStyle(.secondary)
            SymbolButton(title: "Save queued message", symbol: "checkmark", side: 22) { save(message) }
                .imageScale(.small).disabled(empty)
        }
    }

    private func save(_ message: QueuedMessage) {
        editing = nil
        guard text != message.text else { return }
        store.editQueued(message, text: text)
    }
}
