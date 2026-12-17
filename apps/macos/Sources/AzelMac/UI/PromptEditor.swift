import SwiftUI

struct PromptEditor: View {
    @Environment(DesktopStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    let edit: PromptEdit
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit message").font(DesktopFont.headline)
            TextEditor(text: $text).scrollContentBackground(.hidden)
                .font(DesktopFont.font(size: 14)).focused($focused).frame(height: 160)
                .azelInput().accessibilityLabel("Message")
            if !edit.attachments.isEmpty {
                Label("Attachments and mentions will be included.", systemImage: "paperclip")
            }
            Text(edit.inPlace
                ? "Retrying replaces this message and removes everything after it. File changes will stay in place."
                : "Retrying opens a new chat with the earlier turns and your edited message. The original chat and files stay unchanged.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).textSelection(.enabled).foregroundStyle(.red) }
            HStack {
                if sending { LoadingOrbit() }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save and retry") {
                    sending = true
                    Task {
                        do { try await store.retry(edit, text: text) }
                        catch { self.error = error.localizedDescription; sending = false }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && edit.attachments.isEmpty)
            }
        }
        .font(DesktopFont.callout).padding(20).frame(width: 480)
        .background(PanelColor.panel).buttonStyle(ActionButtonStyle())
        .disabled(sending).interactiveDismissDisabled(sending)
        .onAppear { text = edit.text; focused = true }
    }
}
