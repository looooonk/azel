import AppKit
import SwiftUI

struct SettingsSidebar: View {
    @EnvironmentObject private var navigation: DesktopNavigation
    @EnvironmentObject private var prefs: DesktopPreferences
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Settings").font(DesktopFont.font(size: 16, weight: .semibold))
                Spacer()
                SymbolButton(title: "Back to chats", symbol: "xmark", side: 23) { navigation.settings = nil }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption)
                TextField("Search settings", text: $navigation.settingsFilter).textFieldStyle(.plain)
            }
            .padding(.horizontal, 9).frame(height: 27)
            .background(PanelColor.strip, in: Capsule())
            .overlay { Capsule().strokeBorder(PanelColor.line) }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    section("Account", [.usage])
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
    @EnvironmentObject private var navigation: DesktopNavigation
    @Environment(\.colorScheme) private var colorScheme
    let page: SettingsPage
    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var store: DesktopStore

    private var description: String {
        switch page {
        case .usage: "Track your usage and check your limits."
        case .general: "Set up your workspace and message preferences."
        case .appearance: "Choose the colors and fonts you see in the app."
        case .configuration: "Configure the harness for this chat."
        case .personalization: "Choose how your desktop and conversations look."
        case .shortcuts: "Review and change keyboard shortcuts."
        case .connections: "Connect the coding harnesses on this Mac."
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(page.rawValue).font(DesktopFont.font(size: 25, weight: .semibold))
                Text(description).foregroundStyle(.secondary).padding(.top, 5).padding(.bottom, 27)
                switch page {
                case .usage: UsageSettings()
                case .general: general
                case .appearance: appearance
                case .personalization: personalization
                case .configuration: configuration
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
            .padding(.horizontal, 30).padding(.top, 56).padding(.bottom, 40)
            .frame(maxWidth: 720).frame(maxWidth: .infinity)
        }.id(page).background(PanelColor.canvas)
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
            ChoiceMenu(value: $prefs.sendKey, choices: ["Return", "Command–Return"])
        }
        SettingsRow("Follow new replies", "Scroll with a response while you’re at the bottom of the chat.") {
            Toggle("Follow new replies", isOn: $prefs.followReplies).labelsHidden()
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

    @ViewBuilder private var appearance: some View {
        SettingsHeading("Visual style")
        SettingsRow("Color mode", "Use light or dark colors, or follow your system setting.") {
            HStack(spacing: 6) {
                ForEach(["System", "Light", "Dark"], id: \.self) { mode in
                    Button { prefs.appearance = mode } label: {
                        VStack(spacing: 3) {
                            ThemeSample(mode: mode)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(prefs.appearance == mode ? prefs.accent : PanelColor.line,
                                                      lineWidth: prefs.appearance == mode ? 2 : 1)
                                }
                            Text(mode).font(DesktopFont.font(size: 10)).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain).azelHelp(mode).accessibilityLabel(mode)
                        .accessibilityAddTraits(prefs.appearance == mode ? .isSelected : [])
                }
            }
        }
        SettingsRow("Accent", "The color for highlights and selected controls.") {
            ChoiceMenu(value: $prefs.accentName, choices: PanelColor.choices)
        }
        SettingsRow("Conversation font", "The typeface used for chat messages.") {
            ChoiceMenu(value: Binding(get: { prefs.conversationTypeface.rawValue }, set: { name in
                if let face = ConversationTypeface(rawValue: name) { prefs.conversationTypeface = face }
            }), choices: ConversationTypeface.allCases.map(\.rawValue))
        }
        SettingsRow("Text size", "The size of conversation text.") {
            Stepper("\(Int(prefs.textSize)) pt", value: $prefs.textSize, in: 12...20, step: 1).fixedSize()
        }
        SettingsRow("Reduce motion", "Minimize desktop transitions.") {
            Toggle("Reduce motion", isOn: $prefs.reduceMotion).labelsHidden()
        }
        HStack { Spacer(); Button("Reset appearance") {
            prefs.appearance = "System"; prefs.accentName = "Coral"; prefs.textSize = 15
            prefs.conversationTypeface = .openSans; prefs.reduceMotion = false
        }.buttonStyle(.plain).foregroundStyle(prefs.accent) }.padding(.top, 18)
    }

    @ViewBuilder private var personalization: some View {
        SettingsHeading("Conversations")
        SettingsRow("Expand activity", "Open reasoning and tool details when displaying a chat.") {
            Toggle("Expand activity", isOn: $prefs.expandedTools).labelsHidden()
        }
    }

    @ViewBuilder private var configuration: some View {
        SettingsHeading("Current chat")
        SettingsRow("Harness", "The coding agent used for this conversation.") {
            ChoiceMenu(value: Binding(get: { store.harness.rawValue }, set: { if let h = Harness(rawValue: $0) { store.setHarness(h) } }),
                       choices: Harness.allCases.map(\.rawValue), title: { Harness(rawValue: $0)?.title ?? $0 }).disabled(store.selected != nil || store.busy || store.loading)
        }
        SettingsRow("Model", "Models available from the selected harness.") {
            ChoiceMenu(value: Binding(get: { store.model }, set: store.chooseModel), choices: store.models.map(\.id),
                       title: { id in store.models.first { $0.id == id }?.name ?? "Unavailable" }).disabled(store.models.isEmpty || store.busy || store.loading)
        }
        let efforts = store.models.first { $0.id == store.model }?.efforts ?? []
        SettingsRow("Reasoning effort", "How much reasoning the model uses.") {
            ChoiceMenu(value: $store.effort, choices: efforts, title: { $0.isEmpty ? "Unavailable" : effortName($0) }).disabled(efforts.isEmpty || store.busy || store.loading)
        }
        SettingsRow("Permissions", "Actions the harness may take during the next turn.") {
            PermissionPicker(edge: .below)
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
    }
}

struct SettingsHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(DesktopFont.font(size: 13, weight: .semibold)).padding(.top, 19).padding(.bottom, 10)
        Divider()
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: () -> Control
    init(_ title: String, _ detail: String, @ViewBuilder control: @escaping () -> Control) {
        self.title = title; self.detail = detail; self.control = control
    }
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if !detail.isEmpty { Text(detail).font(DesktopFont.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Spacer(minLength: 8)
            control().toggleStyle(.switch).controlSize(.small)
        }.padding(.vertical, 12)
        Divider().opacity(0.55)
    }
}

private struct ThemeSample: View {
    let mode: String
    var body: some View {
        HStack(spacing: 0) {
            if mode != "Dark" { miniature(dark: false) }
            if mode != "Light" { miniature(dark: true) }
        }.frame(width: 61, height: 43).clipShape(RoundedRectangle(cornerRadius: 7))
    }
    private func miniature(dark: Bool) -> some View {
        HStack(spacing: 2) {
            Rectangle().fill(dark ? Color(white: 0.17) : Color(white: 0.88)).frame(width: mode == "System" ? 5 : 10)
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(dark ? Color(white: 0.65) : Color(white: 0.65)).frame(height: 2)
                Capsule().fill(.blue.opacity(0.65)).frame(height: 2).padding(.leading, 7)
                Capsule().fill(dark ? Color(white: 0.37) : Color(white: 0.76)).frame(height: 2).padding(.trailing, 4)
            }.padding(.horizontal, 3)
        }.padding(3).background(dark ? Color(white: 0.09) : Color.white)
    }
}
