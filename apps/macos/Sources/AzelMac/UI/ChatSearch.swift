import AppKit
import SwiftUI

enum SearchCategory: String, CaseIterable {
    case all = "All", actions = "Actions", chats = "Chats", projects = "Projects", files = "Files", text = "Text", archive = "Archive"
}

private struct SearchRequest: Equatable {
    let query: String
    let category: SearchCategory
    let roots: [String]
}

private struct SearchEntry: Identifiable {
    let group: String
    let title: String
    let symbol: String
    var project: DesktopProject?
    let detail: String
    let id: String
    let action: () -> Void
}

struct ChatSearch: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(DesktopPreferences.self) private var prefs
    @State private var query = ""
    @State private var category: SearchCategory
    @State private var matches: [DesktopSession] = []
    @State private var archived: [DesktopSession] = []
    @State private var pages: SessionPages?
    @State private var more: SearchRequest?
    @State private var chatLimit = 100
    @State private var files: [WorkspaceSearchHit] = []
    @State private var fileProject: String?
    @State private var searching = false
    @State private var loaded: SearchRequest?
    @State private var submitted: SearchRequest?
    @State private var selection = SearchSelection()
    @State private var resultIDs: [String] = []
    @FocusState private var focused: Bool

    init(initial: SearchCategory = .all) {
        _category = State(initialValue: initial)
    }

    private var fileScope: DesktopProject? {
        if let id = fileProject { return store.projects.first { $0.id == id } }
        return store.currentProject
    }
    private var fileRoots: [String] { fileScope?.roots ?? [store.cwd] }
    private var placeholder: String {
        switch category {
        case .all: return "Search Azel"
        case .archive: return "Search archived chats"
        default: return "Search \(category.rawValue.lowercased())"
        }
    }

    private var request: SearchRequest {
        SearchRequest(query: query, category: category,
                      roots: category == .files || category == .text ? fileRoots : [])
    }

    var body: some View {
        let current = request
        let rows = entries
        VStack(alignment: .leading, spacing: 0) {
            TextField(placeholder, text: $query).textFieldStyle(.plain).focused($focused)
                .font(DesktopFont.font(size: 15)).padding(.horizontal, 15).frame(height: 44)
                .onSubmit { submit() }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.downArrow) { move(1); return .handled }
            Divider()
            SearchResults(rows: rows, selection: $selection, searching: searching,
                          needsQuery: category == .text && query.isEmpty)
                .onChange(of: rows.map(\.id), initial: true) { _, ids in resultIDs = ids }
            Divider()
            HStack(spacing: 2) {
                ForEach(SearchCategory.allCases.filter { $0 != .archive || category == .archive }, id: \.self) { page in
                    Button { category = page; selection = SearchSelection(); focused = true } label: {
                        Text(page.rawValue).font(DesktopFont.font(size: 12)).padding(.horizontal, 7).frame(height: 25)
                    }.buttonStyle(HoverButtonStyle(active: category == page)).foregroundStyle(category == page ? .primary : .secondary)
                }
                Spacer(minLength: 0)
                if category == .files || category == .text {
                    PopupButton(title: "Search project", edge: .above, trailing: true) {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            Text(fileScope?.name ?? "Workspace").lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 8))
                        }.font(DesktopFont.caption).padding(5)
                    } rows: { dismiss in
                        SelectRow(title: "Workspace", selected: fileProject == "") { fileProject = ""; dismiss() }
                        ForEach(store.projects) { project in
                            SelectRow(title: project.name, selected: project.id == fileScope?.id) { fileProject = project.id; dismiss() }
                        }
                    }
                }
            }.padding(5)
        }
        .frame(maxWidth: 720, maxHeight: 452)
        .background(PanelColor.canvas)
        .onAppear { focused = true }
        .task(id: current) { await search(current) }
        .task(id: more) {
            guard let more, more == request, let pages else { return }
            await readChats(more, after: pages)
            if !Task.isCancelled { self.more = nil }
        }
    }

    // A focused AppKit field editor can keep the original submit closure
    // while results arrive. Read the current state at the time of the key.
    private func submit() {
        if (category == .files || category == .text), searching || loaded != request {
            submitted = request
            return
        }
        let rows = entries
        (rows.first { $0.id == selection.id } ?? rows.first)?.action()
    }

    private func move(_ step: Int) {
        selection.move(step, through: resultIDs, pointer: NSEvent.mouseLocation)
    }

    private func search(_ current: SearchRequest) async {
        guard !Task.isCancelled, current == request else { return }
        if submitted != current { submitted = nil }
        more = nil
        pages = nil
        chatLimit = 100
        matches = []
        files = []
        archived = []
        selection = SearchSelection()
        loaded = current
        searching = false
        if current.category == .actions || current.category == .projects { return }
        if current.query.isEmpty && current.category != .archive && current.category != .files { return }
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        if !current.query.isEmpty {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        }
        switch current.category {
        case .chats, .all, .archive:
            await readChats(current)
        case .files, .text:
            let found = await WorkspaceFileSearch.find(current.query, roots: current.roots, text: current.category == .text)
            guard !Task.isCancelled, current == request else { return }
            files = found
            if submitted == current {
                submitted = nil
                if let first = found.first { open(first) }
            }
        case .actions, .projects: break
        }
    }

    private func readChats(_ current: SearchRequest, after previous: SessionPages? = nil) async {
        let isArchive = current.category == .archive
        let next = await store.searchSessions(current.query, archived: isArchive, after: previous) { results in
            guard current == request else { return }
            if isArchive {
                archived += results
                archived.sort { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
            } else {
                matches += results
            }
        }
        if !Task.isCancelled, current == request { pages = next }
    }

    private func open(_ file: WorkspaceSearchHit) {
        navigation.sheet = nil
        navigation.openFile(PreviewFile(url: file.url, line: file.line))
    }

    private var matchingChats: [DesktopSession] {
        // The sidebar is already sorted by recency.
        guard !query.isEmpty else { return store.sessions }
        let local = store.sessions.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.cwd.localizedCaseInsensitiveContains(query)
        }
        guard loaded == request, !matches.isEmpty else { return local }
        let ids = Set(local.map(\.id))
        return (local + matches.filter { !ids.contains($0.id) }).sorted {
            ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id)
        }
    }

    private var entries: [SearchEntry] {
        var rows: [SearchEntry] = []
        func add(_ group: String, _ title: String, _ symbol: String, _ detail: String = "", id: String? = nil,
                 project: DesktopProject? = nil, matching: Bool = true, _ action: @escaping () -> Void) {
            if matching, !query.isEmpty, !(title + " " + detail).localizedCaseInsensitiveContains(query) { return }
            rows.append(SearchEntry(group: group, title: title, symbol: symbol, project: project, detail: detail, id: id ?? "\(group)/\(title)", action: action))
        }
        if category == .all || category == .actions {
            add("Quick actions", "New chat", "square.and.pencil", prefs.shortcut(.newChat).label) {
                navigation.newChat(nil, store: store, prefs: prefs)
            }
            add("Quick actions", "Open folder", "folder", prefs.shortcut(.openFolder).label) {
                navigation.perform(.openFolder, store: store, prefs: prefs)
            }
            if category == .actions || !query.isEmpty {
                add("Actions", "Create project", "folder.badge.plus") { navigation.sheet = .createProject }
                add("Actions", "Archived chats", "archivebox") { category = .archive; query = "" }
                if let chat = store.selected {
                    if store.canArchive(chat.id) {
                        add("Chat", "Archive chat", "archivebox") { navigation.sheet = nil; store.archive([chat.id]) }
                    }
                    add("Chat", "Toggle pin", "pin") { navigation.sheet = nil; prefs.togglePin(chat.id) }
                }
                add("Navigation", "Switch chat…", "bubble") { category = .chats; query = ""; focused = true }
                for page in SettingsPage.allCases {
                    add("Settings", page.rawValue, page.symbol) { navigation.settings = page; navigation.sheet = nil; navigation.sidebar = true }
                }
            }
        }
        if category == .all || category == .chats {
            let limit = category == .all ? 5 : chatLimit
            let chats = matchingChats.lazy.filter { store.archivedAt[$0.id] == nil }.prefix(limit + 1)
            for chat in chats.prefix(limit) {
                let detail = store.projects.first { $0.id == chat.projectID }?.name ?? (chat.cwd.isEmpty ? chat.harness.title : URL(fileURLWithPath: chat.cwd, isDirectory: true).lastPathComponent)
                add("Chats", chat.title, "bubble", detail, id: chat.id, matching: false) { navigation.visit(chat, store: store) }
            }
            if category == .chats {
                let local = chats.count > limit
                let remote = query.isEmpty ? !store.nextPage.isEmpty : pages?.hasMore == true
                if local || (remote && !searching && loaded == request) {
                    add("Chats", "Show more chats", "chevron.down", more == nil ? "" : "Loading…", matching: false) {
                        guard more == nil else { return }
                        chatLimit += 100
                        if !local {
                            if query.isEmpty { store.loadMore(from: nil) }
                            else { more = request }
                        }
                    }
                }
            }
        }
        if category == .all || category == .projects {
            for project in store.projects {
                add("Projects", project.name, "folder", id: project.id, project: project) {
                    prefs.sidebarOptions.priority = false
                    prefs.sidebarOptions.grouping = .project
                    navigation.expandedProjects.insert(project.id)
                    navigation.settings = nil
                    navigation.sidebar = true
                    navigation.sheet = nil
                    navigation.focusedProjectID = project.id
                }
            }
        }
        if loaded == request, category == .files || category == .text {
            for file in files {
                add(category == .text ? "Matching text" : "Recent files", file.url.lastPathComponent, "doc",
                    file.context, id: file.url.path, matching: false) {
                    open(file)
                }
            }
        }
        if loaded == request, category == .archive {
            for chat in archived {
                add("Archived chats", chat.title, "archivebox", "Restore · \(chat.harness.title)", id: chat.id, matching: false) {
                    Task {
                        do {
                            let peer = try await store.connect(chat.harness)
                            _ = try await peer.request("thread/unarchive", ["threadId": chat.threadID])
                            store.archivedAt[chat.id] = nil
                            archived.removeAll { $0.id == chat.id }
                            store.refresh()
                        } catch { store.notice = error.localizedDescription }
                    }
                }
            }
            if pages?.hasMore == true {
                add("Archived chats", "Show more chats", "chevron.down", more == nil ? "" : "Loading…", matching: false) {
                    more = request
                }
            }
        }
        return rows
    }
}

/// Scrolling the highlighted row into view can move a different row under a
/// stationary pointer. Only return control to hover when the pointer moves.
struct SearchSelection: Equatable {
    private(set) var id: String?
    private var keyboardPointer: CGPoint?

    mutating func move(_ step: Int, through ids: [String], pointer: CGPoint) {
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { $0 == id } ?? 0
        id = ids[min(ids.count - 1, max(0, index + step))]
        keyboardPointer = pointer
    }

    mutating func hover(_ row: String, pointer: CGPoint) {
        guard pointer != keyboardPointer else { return }
        keyboardPointer = nil
        id = row
    }
}

/// Moving the highlight invalidates just the list. Keep query matching
/// and result construction out of pointer and keyboard navigation.
private struct SearchResults: View {
    let rows: [SearchEntry]
    @Binding var selection: SearchSelection
    let searching: Bool
    let needsQuery: Bool

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index == 0 || rows[index - 1].group != row.group {
                            Text(row.group).font(DesktopFont.caption).foregroundStyle(.secondary)
                                .padding(.leading, 9).padding(.top, 8).padding(.bottom, 2)
                        }
                        Button(action: row.action) {
                            HStack(spacing: 8) {
                                if let project = row.project { ProjectGlyph(project: project) }
                                else { Image(systemName: row.symbol).frame(width: 16) }
                                Text(row.title).lineLimit(1)
                                Spacer(minLength: 6)
                                if !row.detail.isEmpty { Text(row.detail).font(DesktopFont.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }.padding(.horizontal, 9).frame(height: 30)
                        }.buttonStyle(HoverButtonStyle(active: selection.id == row.id || (selection.id == nil && index == 0)))
                            .onContinuousHover { phase in
                                if case .active = phase, selection.id != row.id {
                                    selection.hover(row.id, pointer: NSEvent.mouseLocation)
                                }
                            }.id(row.id)
                    }
                    if rows.isEmpty {
                        if searching { SearchSkeleton(rows: 6, detail: true) }
                        else { Text(needsQuery ? "Enter text to search project files." : "No matches")
                            .foregroundStyle(.secondary).padding(14) }
                    }
                }.padding(.horizontal, 5)
            }.scrollIndicators(.hidden)
                .onChange(of: selection.id) { _, id in if let id { scroll.scrollTo(id) } }
        }
    }
}
