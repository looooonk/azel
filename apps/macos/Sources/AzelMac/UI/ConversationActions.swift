import AppKit
import SwiftUI

struct ConversationActions: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @State private var showing = false

    var body: some View {
        if let chat = store.selected {
            SymbolButton(title: "Chat actions", symbol: "ellipsis", active: showing, side: 26) { showing.toggle() }
                .azelPopup(isPresented: $showing, trailing: true) {
                    VStack(spacing: 1) {
                        SelectRow(title: prefs.isPinned(chat.id) ? "Unpin chat" : "Pin chat", symbol: "pin") {
                            prefs.togglePin(chat.id)
                            showing = false
                        }
                        SelectRow(title: "Copy chat title", symbol: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(chat.title, forType: .string)
                            showing = false
                        }
                        SelectRow(title: "Archive chat", symbol: "archivebox") {
                            store.archive([chat.id])
                            showing = false
                        }.disabled(!store.canArchive(chat.id))
                    }.padding(5).frame(width: 185)
                }
            ShareConversation { transcript }
                .frame(width: 26, height: 26)
                .azelHelp("Share conversation")

        }
    }

    private var transcript: String {
        let entries = store.messages.compactMap { message -> String? in
            guard [.user, .assistant].contains(message.role), !message.text.isEmpty else { return nil }
            return "**" + (message.role == .user ? "You" : store.harness.title) + "**\n\n" + message.text
        }
        return (["# " + (store.selected?.title ?? "Chat")] + entries).joined(separator: "\n\n")
    }
}

/// Resolve the transcript only when the user opens the sharing picker, including during streaming.
private struct ShareConversation: NSViewRepresentable {
    let text: () -> String

    final class Button: NSButton {
        var text: (() -> String)?
        private var picker: NSSharingServicePicker?
        @objc func share() {
            guard let text = text?() else { return }
            picker = NSSharingServicePicker(items: [text])
            picker?.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.isBordered = false
        button.bezelStyle = .toolbar
        button.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share conversation")
        button.setAccessibilityLabel("Share conversation")
        button.target = button
        button.action = #selector(Button.share)
        return button
    }

    func updateNSView(_ button: Button, context: Context) { button.text = text }
}
