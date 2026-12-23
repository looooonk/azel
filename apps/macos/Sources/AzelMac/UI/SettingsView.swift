import AppKit
import SwiftUI

struct SettingsSidebar: View {
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(DesktopPreferences.self) private var prefs
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Settings").font(DesktopFont.font(size: 16, weight: .semibold))
                Spacer()
                SymbolButton(title: "Back to chats", symbol: "xmark", side: 23) { navigation.settings = nil }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption)
                TextField("Search settings", text: Bindable(navigation).settingsFilter).textFieldStyle(.plain)
            }
            .padding(.horizontal, 9).frame(height: 27)
            .background(PanelColor.strip, in: Capsule())
            .overlay { Capsule().strokeBorder(PanelColor.line) }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("Account", [.usage, .statistics])
                    section("App", [.general, .appearance, .configuration, .personalization, .shortcuts])
                    section("Coding", [.connections])
                }
            }
        }.padding(.horizontal, 11)
    }

    @ViewBuilder private func section(_ title: String, _ pages: [SettingsPage]) -> some View {
        let filtered = pages.filter { navigation.settingsFilter.isEmpty || $0.rawValue.localizedCaseInsensitiveContains(navigation.settingsFilter) }
        if !filtered.isEmpty {
            Text(title).font(DesktopFont.caption).foregroundStyle(.secondary).padding(.leading, 6).padding(.top, 15).padding(.bottom, 3)
            ForEach(filtered) { page in
                Button { navigation.settings = page } label: {
                    HStack(spacing: 7) {
                        Image(systemName: page.symbol).frame(width: 17)
                        Text(page.rawValue)
                        Spacer()
                    }.padding(.horizontal, 6).frame(height: 30)
                }.buttonStyle(HoverButtonStyle(active: page == navigation.settings))
            }
        }
    }
}

struct SettingsDetail: View {
    @Environment(DesktopNavigation.self) private var navigation
    let page: SettingsPage
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopStore.self) private var store

    private var description: String {
        switch page {
        case .statistics: "Recorded token usages."
        case .usage: "Track your usage and check your limits."
        case .general: "Set up your workspace and message preferences."
        case .appearance: "Choose the colors and fonts you see in the app."
        case .configuration: "Choose the harness, settings and subagents your chats start with."
        case .personalization: "Choose how your desktop and conversations look."
        case .shortcuts: "Review and change keyboard shortcuts."
        case .connections: "Connect coding harnesses."
        }
    }
    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                if page == .statistics {
                    // Center in the viewport even when a legacy scroller takes space from the document.
                    let margin = max(30, (viewport.size.width - 660) / 2)
                    content.frame(width: max(0, viewport.size.width - 2 * margin))
                        .padding(.leading, margin).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    content.padding(.horizontal, viewport.size.width < 410 ? 16 : 30)
                        .frame(maxWidth: 720).frame(maxWidth: .infinity)
                }
            }.id(page).background(PanelColor.canvas)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(page.rawValue).font(DesktopFont.font(size: 25, weight: .semibold))
            Text(description).foregroundStyle(.secondary).padding(.top, 5).padding(.bottom, 27)
            switch page {
            case .usage: UsageSettings()
            case .statistics: StatisticsSettings()
            case .general: general
            case .appearance: AppearanceSettings()
            case .personalization: personalization
            case .configuration: ChatDefaultsSettings()
            case .shortcuts: ShortcutSettings()
            case .connections: connections
            }
            if let error = prefs.fileError { Text(error).foregroundStyle(.red).padding(.top, 10) }
            if let notice = store.notice {
                HStack {
                    Text(notice).textSelection(.enabled); Spacer()
                    SymbolButton(title: "Dismiss message", symbol: "xmark", side: 22) { store.notice = nil }
                }.foregroundStyle(.secondary).padding(.top, 16)
            }
        }
        .buttonStyle(ActionButtonStyle())
        .padding(.top, 56).padding(.bottom, 40)
    }

    @ViewBuilder private var general: some View {
        SettingsHeading("Workspace")
        SettingsRow("Folder for chats outside projects", shortPath(prefs.defaultDirectory)) {
            Button("Change…") {
                navigation.filePicker = FileSelection(folder: prefs.defaultDirectory) { urls in
                    guard let url = urls.first else { return }
                    prefs.defaultDirectory = url.path
                    if store.selected == nil && store.currentProject == nil { store.cwd = url.path }
                }
            }
        }
        SettingsHeading("Composer")
        SettingsRow("Send message", "Use Shift–Return to insert a new line.") {
            ChoiceMenu(value: Bindable(prefs).sendKey, choices: ["Return", "Command–Return"])
        }
        SettingsRow("Follow new replies", "Scroll with a response while you’re at the bottom of the chat.") {
            Toggle("Follow new replies", isOn: Bindable(prefs).followReplies).labelsHidden()
        }
        SettingsHeading("Local storage")
        SettingsRow("Desktop preferences", shortPath(prefs.directory.path)) {
            Button("Reveal") {
                do {
                    try FileManager.default.createDirectory(at: prefs.directory, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    NSWorkspace.shared.activateFileViewerSelecting([prefs.directory])
                } catch { store.notice = error.localizedDescription }
            }
        }

    }

    @ViewBuilder private var personalization: some View {
        SettingsHeading("Conversations")
        SettingsRow("Expand activity", "Open reasoning and tool details when displaying a chat.") {
            Toggle("Expand activity", isOn: Bindable(prefs).expandedTools).labelsHidden()
        }
        SettingsRow("Expand images", "Automatically show image previews from tool calls.") {
            Toggle("Expand images", isOn: Bindable(prefs).expandedImages).labelsHidden()
        }
    }

    @ViewBuilder private var connections: some View {
        SettingsHeading("Harnesses")
        SettingsRow("Codex", "Open the official Codex sign-in page in your browser.") {
            Button("Sign in…") { store.signInToCodex() }
        }
        SettingsRow("Claude Code", "Install Claude Code and run claude auth login in Terminal.") {
            Button("Copy command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("claude auth login", forType: .string)
            }
        }
        SettingsRow("Antigravity", "Install the Antigravity CLI and run agy in Terminal to sign in with Google.") {
            Button("Copy command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("agy", forType: .string)
            }
        }
    }
}

struct SettingsHeading: View {
    let title: String
    var harness: Harness?
    init(_ title: String, harness: Harness? = nil) { self.title = title; self.harness = harness }
    var body: some View {
        HStack(spacing: 7) {
            if let harness { BrandMark.harness(harness, size: 13) }
            Text(title).font(DesktopFont.font(size: 13, weight: .semibold))
        }.padding(.top, 19).padding(.bottom, 10)
        Divider()
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: () -> Control
    init(_ title: String, _ detail: String = "", @ViewBuilder control: @escaping () -> Control) {
        self.title = title; self.detail = detail; self.control = control
    }
    private var label: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.medium)
            if !detail.isEmpty { Text(detail).font(DesktopFont.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                label.frame(idealWidth: detail.isEmpty ? 126 : 180, maxWidth: .infinity, alignment: .leading)
                control().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 7) {
                label
                control()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(AzelSwitchStyle()).controlSize(.small)
        .padding(.vertical, 12)
        Divider().opacity(0.55)
    }
}
