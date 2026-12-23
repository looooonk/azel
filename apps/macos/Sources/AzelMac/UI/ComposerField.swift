import SwiftUI

/// Only the text field and the delivery buttons depend on every keystroke.
/// Keep input observation out of the menus, queue, attachments and project strip.
struct ComposerField: View {
    let dictationRequest: Int
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopNavigation.self) private var navigation
    @State private var editorHeight: CGFloat = 38

    var body: some View {
        ZStack(alignment: .topLeading) {
            if store.draft.isEmpty {
                Text(store.busy ? "Send now, or press Tab to queue" : "Work with \(store.harness.title)")
                    .foregroundStyle(.tertiary).lineLimit(1)
                    .font(DesktopFont.font(size: 14)).allowsHitTesting(false).accessibilityHidden(true)
            }
            MessageEditor(text: Bindable(store).draft, height: $editorHeight, focusRequest: navigation.composerFocus,
                          dictationRequest: dictationRequest, sendKey: prefs.sendKey,
                          onPasteFiles: store.addComposerFiles,
                          onPasteAttachments: { store.attachments.append(contentsOf: $0) },
                          onDictationUnavailable: {
                              store.notice = "Dictation is unavailable. Enable Dictation in System Settings → Keyboard."
                          },
                          onQueue: store.busy ? { store.deliver(.afterTurn) } : nil,
                          onSwitchHarness: store.selected == nil ? { store.setHarness(store.harness.next) } : nil) {
                if store.canSendDraft { store.send() } else if store.canSteerDraft { store.deliver(.now) }
            }
                .frame(minHeight: 38, idealHeight: editorHeight, maxHeight: editorHeight)
                .id(store.selectionVersion)
        }.padding(.horizontal, 5).padding(.top, 4)
    }
}

struct ComposerDeliveryButtons: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs

    var body: some View {
        let canSend = store.canSendDraft
        let canSteer = store.canSteerDraft
        let stops = store.busy && !canSteer
        if canSteer {
            SymbolButton(title: "Stop response", symbol: "stop.circle", side: 26) { store.stop() }
        }
        Button {
            if store.canSteerDraft { store.deliver(.now) }
            else if store.busy { store.stop() }
            else if store.canSendDraft { store.send() }
        } label: {
            Image(systemName: stops ? "stop.fill" : "arrow.up")
                .font(.system(size: stops ? 11 : 14, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(PanelColor.canvas)
                .background(Color.primary.opacity(canSend || store.busy ? 1 : 0.38), in: Circle())
        }.buttonStyle(.plain).disabled(store.busy ? canSteer && store.submitting : !canSend)
            .padding(.leading, 3)
            .accessibilityLabel(stops ? "Stop response" : canSteer ? "Send now" : "Send message")
            .azelHelp(stops ? "Stop response" : canSteer ? "Send now (\(prefs.sendKey)) or queue (Tab)" : "Send message (\(prefs.sendKey))")
    }
}

private extension DesktopStore {
    var hasDraft: Bool {
        if !attachments.isEmpty { return true }
        let whitespace = CharacterSet.whitespacesAndNewlines
        return draft.unicodeScalars.contains { !whitespace.contains($0) }
    }

    var canSendDraft: Bool {
        !loading && !sending && !submitting && !busy && !model.isEmpty && hasDraft
    }

    /// A draft written during a turn goes into it, or waits for it to end with Tab.
    var canSteerDraft: Bool { busy && !loading && hasDraft }
}
