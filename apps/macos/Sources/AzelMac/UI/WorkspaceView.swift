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
    case general = "General"
    case appearance = "Appearance"
    case configuration = "Configuration"
    case personalization = "Personalization"
    case shortcuts = "Keyboard shortcuts"
    case connections = "Connections"
    var id: Self { self }
    var symbol: String {
        switch self {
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
    @Published var filePicker: FileSelection?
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
        .background(PanelColor.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 720, minHeight: 480)
        .animation(animate, value: navigation.sidebar)
        .popupHost()
        .workspaceDialogs(navigation)
        .textEditingMenus()
        .hintHost()
        .font(DesktopFont.font(size: 13))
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
                    PopupButton(title: "Settings pages", edge: .beside) {
                        Image(systemName: "list.bullet").frame(width: 34, height: 34)
                    } rows: { dismiss in
                        ForEach(SettingsPage.allCases) { page in
                            SelectRow(title: page.rawValue, symbol: page.symbol, selected: page == navigation.settings) {
                                navigation.settings = page; dismiss()
                            }
                        }
                    }
                }
            }
            Spacer()
            SymbolButton(title: "Settings", symbol: "gearshape", active: navigation.settings != nil, side: 32) {
                navigation.perform(.settings, store: store, prefs: prefs)
            }

        }
        .padding(.bottom, 9).frame(width: 51)
        .background(PanelColor.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(PanelColor.line).frame(width: 1) }
    }
}

private struct ChatWorkspace: View {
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
                    Text(selected.title).lineLimit(1).font(DesktopFont.font(size: 13, weight: .medium))
                    Text(selected.harness.title).foregroundStyle(.tertiary).font(DesktopFont.caption)
                }
                Spacer()
                if store.loading { ProgressView().controlSize(.small).accessibilityLabel("Loading chats") }
                InspectorButton(tab: $inspector)
            }.padding(.horizontal, 20).frame(height: 42)

            if let notice = store.notice {
                HStack {
                    Image(systemName: "exclamationmark.circle")
                    Text(notice).font(DesktopFont.callout).textSelection(.enabled)
                    Spacer()
                    SymbolButton(title: "Dismiss message", symbol: "xmark", side: 24) { store.notice = nil }
                }
                .padding(8).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 20).frame(maxWidth: 790)
            }

            if store.messages.isEmpty && store.selected == nil && !store.busy {
                VStack(spacing: 18) {
                    BrandMark.image(BrandMark.orbit, size: 44).foregroundStyle(.primary)
                    Text("What should we build?").font(DesktopFont.font(size: 25, weight: .regular))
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
