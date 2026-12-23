import AppKit
import SwiftUI

@main
struct AzelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private static var desktop: URL { DesktopStore.defaultWorkspace.deletingLastPathComponent() }
    @State private var store = DesktopStore(
        chatSettings: .saved(),
        turnSpeedHistory: TurnSpeedHistory(directory: desktop.appendingPathComponent("turn-speeds")),
        statisticsFile: desktop.appendingPathComponent("statistics/daily-v1.json"),
        limitsFile: desktop.appendingPathComponent("usage/limits-v1.json"),
        agentDirectory: desktop.appendingPathComponent("agent-runs")
    )
    @State private var prefs = DesktopPreferences()
    @State private var navigation = DesktopNavigation()

    var body: some Scene {
        Window("Azel", id: "workspace") {
            WorkspaceView()
                .environment(store)
                .environment(prefs)
                .environment(navigation)
                .themeHost(prefs)
        }
        .defaultSize(width: 1180, height: 775)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) { command(.newChat); command(.openFolder) }
            CommandGroup(replacing: .appSettings) { command(.settings) }
            CommandMenu("Chat") {
                Button("New detail tab") { navigation.inspector.showNewTabMenu() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(navigation.settings != nil || navigation.sheet != nil || navigation.filePicker != nil)
                command(.search)
                command(.previousUnreadOrActive)
                command(.nextUnreadOrActive)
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
            .disabled(navigation.sheet != nil || navigation.filePicker != nil
                || (action.changesChat && !store.canChangeChat))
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
