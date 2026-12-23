import AppKit
import SwiftUI

struct ShortcutSettings: View {
    @Environment(DesktopPreferences.self) private var prefs
    @State private var query = ""
    @State private var recording: DesktopAction?
    @State private var issue: String?

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search shortcuts", text: $query).textFieldStyle(.plain)
            Button("Reset shortcuts") { recording = nil; issue = nil; prefs.resetShortcuts() }
                .controlSize(.small)
        }.padding(9).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 8))
        SettingsHeading("Desktop")
        ForEach(DesktopAction.allCases.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { action in
            let active = recording == action
            let prompt = issue ?? "Press a shortcut, or Escape to cancel."
            SettingsRow(action.title, active ? prompt : "") {
                Button {
                    issue = nil
                    recording = active ? nil : action
                } label: {
                    HStack(spacing: 7) {
                        Text(active ? "Recording…" : prefs.shortcut(action).label)
                        Image(systemName: active ? "xmark" : "pencil").font(.caption)
                    }
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
                    .accessibilityLabel("Change shortcut for \(action.title), \(prefs.shortcut(action).label)")
            }
        }
        if query.isEmpty || "Switch harness".localizedCaseInsensitiveContains(query) {
            SettingsRow("Switch harness", "Works while you write the first message of a new chat.") {
                Text("⇧⇥").foregroundStyle(.secondary).accessibilityLabel("Shift Tab")
            }
        }
        if query.isEmpty || "Close settings".localizedCaseInsensitiveContains(query) {
            SettingsRow("Close settings") { Text("Esc").foregroundStyle(.secondary) }
        }
        if let recording {
            KeyCapture { event in
                if event.keyCode == 53 { self.recording = nil; issue = nil; return }
                guard let shortcut = Shortcut(event: event) else {
                    issue = "Use Command, Control, or Option with a letter, number, punctuation key, ↑, or ↓."
                    return
                }
                issue = prefs.setShortcut(shortcut, for: recording)
                if issue == nil { self.recording = nil }
            }.frame(width: 0, height: 0).workspaceEscape { self.recording = nil; issue = nil }
        }
    }
}

/// A window-local key monitor runs only while the shortcut editor is recording.
private struct KeyCapture: NSViewRepresentable {
    var onKey: (NSEvent) -> Void
    final class CaptureView: NSView {
        var onKey: ((NSEvent) -> Void)?
        var token: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.window === event.window else { return event }
                self.onKey?(event)
                return nil
            }
        }
        func stop() { if let token { NSEvent.removeMonitor(token); self.token = nil } }
    }
    func makeNSView(context: Context) -> CaptureView { CaptureView() }
    func updateNSView(_ view: CaptureView, context: Context) { view.onKey = onKey }
    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.stop() }
}
