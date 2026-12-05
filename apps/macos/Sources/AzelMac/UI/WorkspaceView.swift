import AppKit
import SwiftUI

enum WorkspaceSheet: Identifiable {
    case search, createProject, editProject(DesktopProject)
    var id: String {
        switch self {
        case .search: "search"
        case .createProject: "new-project"
        case .editProject(let project): "edit-\(project.id)"
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case profile = "Profile"
    case general = "General"
    case appearance = "Appearance"
    case configuration = "Configuration"
    case personalization = "Personalization"
    case shortcuts = "Keyboard shortcuts"
    case connections = "Connections"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .profile: "person.crop.circle"
        case .general: "gearshape"
        case .appearance: "sun.max"
        case .configuration: "slider.horizontal.3"
        case .personalization: "paintpalette"
        case .shortcuts: "keyboard"
        case .connections: "link"
        }
    }
}

@MainActor
final class DesktopNavigation: ObservableObject {
    @Published var settings: SettingsPage?
    @Published var sheet: WorkspaceSheet?
    @Published var sidebar = true
    @Published var composerFocus = 0
    @Published var settingsFilter = ""

    func newChat(_ project: DesktopProject?, store: DesktopStore, prefs: DesktopPreferences) {
        guard !store.sending else { return }
        store.newChat(in: project)
        if project?.roots.first == nil { store.cwd = prefs.defaultDirectory }
        settings = nil
        sheet = nil
        composerFocus += 1
    }

    func perform(_ action: DesktopAction, store: DesktopStore, prefs: DesktopPreferences) {
        switch action {
        case .newChat: newChat(nil, store: store, prefs: prefs)
        case .search: sheet = .search
        case .sidebar: sidebar.toggle()
        case .composer:
            settings = nil
            composerFocus += 1
        case .refresh: store.refresh()
        case .settings:
            sheet = nil
            settings = .general
            sidebar = true
        }
    }
}

struct WorkspaceView: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var navigation: DesktopNavigation
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var sidebarWidth: CGFloat = 238
    @State private var initialWidth: CGFloat?
    @State private var showProfile = false

    private var animate: Animation? {
        (systemReduceMotion || prefs.reduceMotion) ? nil : .easeOut(duration: 0.16)
    }

    var body: some View {
        HStack(spacing: 0) {
            rail
            if navigation.sidebar {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        SymbolButton(title: "Hide sidebar", symbol: "sidebar.left", side: 24) {
                            navigation.sidebar = false
                        }
                        Spacer()
                    }.padding(.leading, 38).frame(height: 40)
                    if navigation.settings != nil { SettingsSidebar() } else { ProjectSidebar() }
                }
                .frame(width: sidebarWidth)
                .background(PanelColor.sidebar)
                .overlay(alignment: .trailing) { sidebarDivider }
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            VStack(spacing: 0) {
                if let page = navigation.settings {
                    SettingsDetail(page: page)
                } else {
                    ChatWorkspace()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 13))
        .background(PanelColor.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 720, minHeight: 480)
        .animation(animate, value: navigation.sidebar)
        .sheet(item: $navigation.sheet) { sheet in
            switch sheet {
            case .search: ChatSearch()
            case .createProject: ProjectEditor(project: nil)
            case .editProject(let project): ProjectEditor(project: project)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.shutdown() }
        .task {
            if store.selected == nil { store.cwd = prefs.defaultDirectory }
            store.start()
        }
    }

    private var sidebarDivider: some View {
        Rectangle().fill(PanelColor.line).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 6).contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(coordinateSpace: .global)
                        .onChanged { value in
                            let start = initialWidth ?? sidebarWidth
                            initialWidth = start
                            sidebarWidth = min(330, max(188, start + value.translation.width))
                        }.onEnded { _ in initialWidth = nil })
            }
    }

    private var rail: some View {
        VStack(spacing: 9) {
            Color.clear.frame(height: 36)
            SymbolButton(title: "Chats", symbol: navigation.settings == nil ? "house.fill" : "house",
                         active: navigation.settings == nil, side: 34) { navigation.settings = nil }
            SymbolButton(title: "Search chats", symbol: "magnifyingglass", side: 34) {
                navigation.sheet = .search
            }
            SymbolButton(title: "New project", symbol: "folder.badge.plus", side: 34) {
                navigation.sheet = .createProject
            }
            if !navigation.sidebar {
                SymbolButton(title: "Show sidebar", symbol: "sidebar.left", side: 34) { navigation.sidebar = true }
                if navigation.settings != nil {
                    Menu {
                        ForEach(SettingsPage.allCases) { page in
                            Button(page.rawValue) { navigation.settings = page }
                        }
                    } label: { Image(systemName: "list.bullet").frame(width: 34, height: 34) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Settings pages")
                }
            }
            Spacer()
            SymbolButton(title: "Settings", symbol: "gearshape", active: navigation.settings != nil, side: 32) {
                navigation.perform(.settings, store: store, prefs: prefs)
            }
            Button { showProfile.toggle() } label: { Avatar().frame(width: 35, height: 34) }
                .buttonStyle(HoverButtonStyle(active: showProfile))
                .help(prefs.profileTitle).accessibilityLabel("Profile menu")
                .popover(isPresented: $showProfile, arrowEdge: .trailing) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack { Avatar(size: 28); Text(prefs.profileTitle).fontWeight(.semibold) }
                            .padding(8)
                        Divider().padding(.vertical, 3)
                        ForEach([SettingsPage.personalization, .profile, .general]) { page in
                            SelectRow(title: page == .general ? "Settings" : page.rawValue, symbol: page.symbol) {
                                showProfile = false
                                navigation.sidebar = true
                                navigation.settings = page
                            }
                        }
                    }.padding(6).frame(width: 218)
                }
        }
        .padding(.bottom, 9).frame(width: 51)
        .background(PanelColor.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(PanelColor.line).frame(width: 1) }
    }
}

private struct ChatWorkspace: View {
    private static let wordmark = NSImage(data: Data(PackageResources.AzelWordmark_png))

    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation

    @State private var inspector: InspectorTab?

    var body: some View {
        GeometryReader { bounds in
            HStack(spacing: 0) {
                if inspector == nil || bounds.size.width >= 730 {
                    conversation
                }
                if inspector != nil {
                    Divider()
                    ConversationInspector(tab: $inspector)
                        .frame(width: bounds.size.width < 730 ? bounds.size.width - 1 : max(310, bounds.size.width * 0.44))
                }
            }
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !navigation.sidebar { Spacer().frame(width: 24) }
                if let selected = store.selected {
                    Text(selected.title).lineLimit(1).font(.system(size: 13, weight: .medium))
                    Text(selected.harness.title).foregroundStyle(.tertiary).font(.caption)
                }
                Spacer()
                if store.loading { ProgressView().controlSize(.small).accessibilityLabel("Loading chats") }
                InspectorButton(tab: $inspector)
            }.padding(.horizontal, 20).frame(height: 42)

            if let notice = store.notice {
                HStack {
                    Image(systemName: "exclamationmark.circle")
                    Text(notice).font(.callout).textSelection(.enabled)
                    Spacer()
                    SymbolButton(title: "Dismiss message", symbol: "xmark", side: 24) { store.notice = nil }
                }
                .padding(8).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 20).frame(maxWidth: 790)
            }

            if store.messages.isEmpty && store.selected == nil && !store.busy {
                VStack(spacing: 18) {
                    if let wordmark = Self.wordmark {
                        Image(nsImage: wordmark)
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 126, height: 36)
                            .foregroundStyle(.primary)
                            .accessibilityLabel("Azel")
                    }
                    Text(prefs.personalGreeting && !prefs.displayName.isEmpty ? "What should we build, \(prefs.displayName)?" : "What should we build?").font(.system(size: 25, weight: .regular))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TranscriptView()
            }
            if let prompt = store.approval {
                ApprovalCard(prompt: prompt).id(prompt.id).padding(.horizontal, 20).frame(maxWidth: 776)
            }
            ComposerView()
                .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
                .frame(maxWidth: 776)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelColor.canvas)
    }
}
