import SwiftUI

enum WorkspaceSheet: Identifiable {
    case search, projects, archive, createProject, editProject(DesktopProject)
    var id: String {
        switch self {
        case .search: "search"
        case .projects: "projects"
        case .archive: "archive"
        case .createProject: "new-project"
        case .editProject(let project): "edit-\(project.id)"
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case usage = "Usage"
    case statistics = "Statistics"
    case general = "General"
    case appearance = "Appearance"
    case configuration = "Configuration"
    case personalization = "Personalization"
    case shortcuts = "Keyboard shortcuts"
    case connections = "Connections"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .statistics: "chart.bar.xaxis"
        case .usage: "gauge.with.dots.needle.67percent"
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
@Observable
final class DesktopNavigation {
    let inspector = InspectorNavigation()

    func openFile(_ file: PreviewFile) {
        settings = nil
        sheet = nil
        inspector.open(.file(file))
    }

    var settings: SettingsPage?
    var sheet: WorkspaceSheet?
    var filePicker: FileSelection?
    var sidebar = true
    var composerFocus = 0
    /// A shortcut can arrive in Settings while the chat has no view to observe the request.
    var revealComposer = false
    var settingsFilter = ""
    private(set) var history: [WorkspaceLocation] = []
    var historyIndex = -1
    var expandedProjects: Set<String> = []
    var focusedProjectID: String?

    func visit(_ chat: DesktopSession, store: DesktopStore) {
        guard store.canChangeChat, store.archivedAt[chat.id] == nil else { return }
        if store.selected?.id != chat.id {
            remember(store)
            let chat = store.sessionIndex[chat.id] ?? chat
            append(.chat(chat))
            store.open(chat)
        }
        settings = nil
        sheet = nil
    }

    private func cycleChats(_ action: DesktopAction, store: DesktopStore) {
        guard store.canChangeChat, sheet == nil, filePicker == nil else { return }
        func order(_ chat: DesktopSession) -> (Date, String) {
            let live = store.threadStates[chat.id]?.lastPromptAt
            return (max(live ?? .distantPast, chat.listedPromptAt ?? .distantPast), chat.id)
        }

        // Visiting clears the unread dot. Use the open chat's prompt as the cursor
        // even when the chat itself no longer qualifies.
        let next = action == .nextUnreadOrActive
        let selected = store.selected
        let current = selected.map(order)
        let unread = store.unread
        let chats = store.sessions.filter {
            $0.id != selected?.id && ($0.active || unread.contains($0.id) || store.pendingPrompt(for: $0) != nil)
        }.sorted { next ? order($0) > order($1) : order($0) < order($1) }
        let adjacent = chats.first { chat in
            guard let current else { return true }
            return next ? order(chat) < current : order(chat) > current
        }
        if let destination = adjacent ?? chats.first { visit(destination, store: store) }
    }

    func navigateHistory(_ delta: Int, store: DesktopStore) {
        guard let index = historyDestination(delta, store: store) else { return }
        remember(store)
        historyIndex = index
        settings = nil
        sheet = nil
        history[index].open(in: store)
    }

    func historyDestination(_ delta: Int, store: DesktopStore) -> Int? {
        guard store.canChangeChat, delta == -1 || delta == 1 else { return nil }
        var index = historyIndex + delta
        while history.indices.contains(index) {
            if case .chat(let chat) = history[index], store.archivedAt[chat.id] != nil {
                index += delta
                continue
            }
            return index
        }
        return nil
    }

    func newChat(_ project: DesktopProject?, store: DesktopStore, prefs: DesktopPreferences) {
        guard store.canChangeChat else { return }
        let leavingDraft = store.selected != nil || store.draftProjectID != project?.id
            || !store.draft.isEmpty || !store.attachments.isEmpty || !store.mentions.isEmpty || store.goal != nil
        remember(store)
        store.newChat(in: project)
        if project?.roots.first == nil { store.cwd = prefs.defaultDirectory }
        if leavingDraft { append(WorkspaceLocation(store)) } else { history[historyIndex] = WorkspaceLocation(store) }
        settings = nil
        sheet = nil
        composerFocus += 1
    }

    private func remember(_ store: DesktopStore) {
        let current = WorkspaceLocation(store)
        if history.indices.contains(historyIndex) { history[historyIndex] = current }
        else { append(current) }
    }

    private func append(_ location: WorkspaceLocation) {
        if historyIndex + 1 < history.count {
            history.removeSubrange((historyIndex + 1)...)
        }
        history.append(location)
        historyIndex = history.count - 1
    }

    func perform(_ action: DesktopAction, store: DesktopStore, prefs: DesktopPreferences) {
        switch action {
        case .newChat: newChat(nil, store: store, prefs: prefs)
        case .openFolder:
            guard store.canChangeChat else { return }
            sheet = nil
            filePicker = FileSelection(folder: store.cwd) { urls in
                guard store.canChangeChat, let folder = urls.first else { return }
                self.newChat(nil, store: store, prefs: prefs)
                store.cwd = folder.path
            }
        case .search: sheet = .search
        case .previousUnreadOrActive, .nextUnreadOrActive: cycleChats(action, store: store)
        case .sidebar: sidebar.toggle()
        case .composer:
            settings = nil
            revealComposer = true
            composerFocus += 1
        case .refresh: store.refresh()
        case .settings:
            sheet = nil
            settings = .general
            sidebar = true
        }
    }
}
