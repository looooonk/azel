import AppKit
import SwiftUI

struct WorkspaceView: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var sidebarWidth: CGFloat = 238
    @State private var initialWidth: CGFloat?

    private var animate: Animation? {
        (systemReduceMotion || prefs.reduceMotion) ? nil : .easeOut(duration: 0.16)
    }

    private var inspectorWorkspace: InspectorWorkspace {
        if let chat = store.selected { return .chat(chat.id) }
        return .draft(project: store.draftProjectID, directory: store.cwd)
    }

    var body: some View {
        // Keep workspace geometry independent of the intrinsic size of modal fields and lists.
        GeometryReader { viewport in
            workspace.frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
        .background(PanelColor.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 720, minHeight: 480)
        .popupHost()
        .workspaceDialogs(navigation)
        .workspaceEscapeHost()
        .textEditingMenus()
        .hintHost()
        .transcriptImageLightbox()
        .environment(\.desktopMotion, animate)
        .font(DesktopFont.font(size: 13))
        .onChange(of: inspectorWorkspace, initial: true) { _, workspace in
            navigation.inspector.visit(workspace, sendingDraft: store.sending)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.shutdown() }
        .onChange(of: prefs.chatDefaults) { _, defaults in store.updateChatDefaults(defaults) }
        .task {
            // Before the first refresh, which reads the model catalog of the harness a new chat opens with.
            store.updateChatDefaults(prefs.chatDefaults)
            if store.selected == nil { store.cwd = prefs.defaultDirectory }
            store.start()
        }
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            rail
            if navigation.sidebar {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        SymbolButton(title: "Hide sidebar \(prefs.shortcut(.sidebar).label)", symbol: "sidebar.left", side: 24) {
                            navigation.sidebar = false
                        }
                        Spacer()
                        SymbolButton(title: "Back", symbol: "chevron.left", side: 23) { navigation.navigateHistory(-1, store: store) }
                            .disabled(navigation.historyDestination(-1, store: store) == nil)
                        SymbolButton(title: "Forward", symbol: "chevron.right", side: 23) { navigation.navigateHistory(1, store: store) }
                            .disabled(navigation.historyDestination(1, store: store) == nil)
                    }.padding(.leading, 38).padding(.trailing, 9).frame(height: 40)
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
                        .background { Color.clear.workspaceEscape { navigation.settings = nil } }
                } else {
                    ChatWorkspace(inspector: navigation.inspector)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(animate, value: navigation.settings)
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
            SymbolButton(title: "Projects", symbol: "square.stack", side: 34) { navigation.sheet = .projects }
            SymbolButton(title: "Archived chats", symbol: "archivebox", side: 34) { navigation.sheet = .archive }
            PopupButton(title: "More", edge: .beside) {
                Image(systemName: "ellipsis").frame(width: 34, height: 34)
            } rows: { dismiss in
                SelectRow(title: "Search chats", symbol: "magnifyingglass") { dismiss(); navigation.sheet = .search }
                SelectRow(title: "New project", symbol: "folder.badge.plus") { dismiss(); navigation.sheet = .createProject }
                SelectRow(title: "Connections", symbol: "network") {
                    dismiss(); navigation.settings = .connections; navigation.sidebar = true
                }
            }
            if !navigation.sidebar {
                SymbolButton(title: "Show sidebar \(prefs.shortcut(.sidebar).label)", symbol: "sidebar.left", side: 34) { navigation.sidebar = true }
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
            SidebarUsageMeters()
            SymbolButton(title: "Settings \(prefs.shortcut(.settings).label)", symbol: "gearshape", active: navigation.settings != nil, side: 32) {
                navigation.perform(.settings, store: store, prefs: prefs)
            }

        }
        .padding(.bottom, 9).frame(width: 51)
        .background(PanelColor.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(PanelColor.line).frame(width: 1) }
    }
}
