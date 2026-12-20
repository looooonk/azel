import SwiftUI

/// Replaces the regular draft inside the composer until the user retries or cancels.
struct PromptEditor: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopNavigation.self) private var navigation
    @Bindable var edit: PromptEdit
    @State private var editorHeight: CGFloat = 38
    @State private var error: String?

    private var canRetry: Bool {
        guard !edit.saving, !store.busy, !store.loading, store.canChangeChat else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines
        return !edit.attachments.isEmpty || edit.text.unicodeScalars.contains { !whitespace.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 3) {
                Label("Editing message", systemImage: "pencil").fontWeight(.medium)
                Text(edit.inPlace
                    ? "Retrying replaces this message and removes later messages. File changes stay in place."
                    : "Retrying opens a new chat with the earlier messages. The original chat and files stay unchanged.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !edit.attachments.isEmpty {
                    Label("Original attachments and mentions included", systemImage: "paperclip")
                        .foregroundStyle(.secondary)
                }
            }.font(DesktopFont.font(size: 12)).padding(.horizontal, 5)

            MessageEditor(text: $edit.text, height: $editorHeight, focusRequest: navigation.composerFocus,
                          sendKey: prefs.sendKey, onSend: save)
                .frame(minHeight: 38, idealHeight: editorHeight, maxHeight: editorHeight)
                .padding(.horizontal, 5).padding(.top, 4)

            if let error {
                let message = Text(error).font(DesktopFont.callout).textSelection(.enabled).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView { message }
                }
                .frame(maxHeight: 48, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 5)
            }
            HStack {
                if edit.saving { LoadingOrbit() }
                Spacer()
                Button("Cancel", action: cancel).azelHelp("Cancel editing (Esc)")
                Button("Save and retry", action: save)
                    .buttonStyle(ActionButtonStyle(prominent: true))
                    .disabled(!canRetry)
                    .azelHelp("Save and retry (\(prefs.sendKey))")
            }.buttonStyle(ActionButtonStyle())
        }
        .disabled(edit.saving)
        .workspaceEscape(cancel)
    }

    private func cancel() {
        guard !edit.saving, store.editingPrompt === edit else { return }
        store.editingPrompt = nil
    }

    private func save() {
        guard canRetry else { return }
        error = nil
        Task {
            do { try await store.retry(edit) }
            catch {
                self.error = error.localizedDescription
                navigation.composerFocus += 1
            }
        }
    }
}
