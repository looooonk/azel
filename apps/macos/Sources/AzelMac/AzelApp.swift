import AppKit
import SwiftUI

@main
struct AzelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = DesktopStore()
    @StateObject private var prefs = DesktopPreferences()
    @StateObject private var navigation = DesktopNavigation()

    var body: some Scene {
        Window("Azel", id: "workspace") {
            WorkspaceView()
                .environmentObject(store)
                .environmentObject(prefs)
                .environmentObject(navigation)
                .tint(prefs.accent)
                .preferredColorScheme(prefs.colorScheme)
        }
        .defaultSize(width: 1180, height: 775)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) { command(.newChat); command(.openFolder) }
            CommandGroup(replacing: .appSettings) { command(.settings) }
            CommandMenu("Chat") {
                Button("New detail tab") { navigation.inspector.showNewTabMenu() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(navigation.settings != nil || navigation.sheet != nil || navigation.filePicker != nil)
                command(.search)
                command(.composer)
                command(.sidebar)
                Divider()
                command(.refresh)
                Button("Stop response") { store.stop() }.disabled(!store.busy)
            }
        }
    }

    private func command(_ action: DesktopAction) -> some View {
        let shortcut = prefs.shortcut(action)
        return Button(action.title) { navigation.perform(action, store: store, prefs: prefs) }
            .keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
            .disabled(navigation.sheet != nil || navigation.filePicker != nil || (action == .newChat && (store.sending)))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftPM's unbundled development executable also needs a foreground window.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
