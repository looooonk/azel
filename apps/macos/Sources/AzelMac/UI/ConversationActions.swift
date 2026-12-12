import AppKit
import SwiftUI

struct ConversationActions: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @State private var showing = false
    @State private var sharing = false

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
            SymbolButton(title: "Share conversation", symbol: "square.and.arrow.up", side: 26) {
                sharing = true
            }.background { ShareConversation(showing: $sharing) { transcript } }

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
    @Binding var showing: Bool
    let text: () -> String

    final class Anchor: NSView {
        var picker: NSSharingServicePicker?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        guard showing else { return }
        DispatchQueue.main.async {
            guard showing, anchor.window != nil else { return }
            showing = false
            anchor.picker = NSSharingServicePicker(items: [text()])
            anchor.picker?.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        }
    }
}
