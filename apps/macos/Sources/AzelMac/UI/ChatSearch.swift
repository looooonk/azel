import AppKit
import SwiftUI

enum SearchCategory: String, CaseIterable {
    case all = "All", actions = "Actions", chats = "Chats", projects = "Projects", files = "Files", text = "Text", archive = "Archive"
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
    @State private var files: [WorkspaceSearchHit] = []
    @State private var fileProject: String?
    @State private var searching = false
    @State private var selection: String?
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

    var body: some View {
        let rows = entries
        VStack(alignment: .leading, spacing: 0) {
            TextField(placeholder, text: $query).textFieldStyle(.plain).focused($focused)
                .font(DesktopFont.font(size: 15)).padding(.horizontal, 15).frame(height: 44)
                .onSubmit { (rows.first { $0.id == selection } ?? rows.first)?.action() }
                .onKeyPress(.upArrow) { move(-1, through: rows); return .handled }
                .onKeyPress(.downArrow) { move(1, through: rows); return .handled }
            Divider()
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
                            }.buttonStyle(HoverButtonStyle(active: selection == row.id || (selection == nil && index == 0)))
                                .onHover { if $0 { selection = row.id } }.id(row.id)
                        }
                        if rows.isEmpty {
                            if searching { SearchSkeleton(rows: 6, detail: true) }
                            else { Text(category == .text && query.isEmpty ? "Enter text to search project files." : "No matches")
                                .foregroundStyle(.secondary).padding(14) }
                        }
                    }.padding(.horizontal, 5)
                }.scrollIndicators(.hidden)
                    .onChange(of: selection) { _, id in if let id { scroll.scrollTo(id) } }
            }
            Divider()
            HStack(spacing: 2) {
                ForEach(SearchCategory.allCases.filter { $0 != .archive || category == .archive }, id: \.self) { page in
                    Button { category = page; selection = nil; focused = true } label: {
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
        .task(id: "\(query)|\(category)|\(fileRoots.joined(separator: "|"))") { await search() }
    }

    private func move(_ step: Int, through rows: [SearchEntry]) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[min(rows.count - 1, max(0, index + step))].id
    }

    private func search() async {
        matches = []; files = []; archived = []; selection = nil
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        switch category {
        case .chats, .all:
            let found = await store.searchSessions(query)
            if !Task.isCancelled { matches = found }
        case .files, .text:
            let found = await WorkspaceFileSearch.find(query, roots: fileRoots, text: category == .text)
            if !Task.isCancelled { files = found }
        case .archive:
            var found: [DesktopSession] = []
            for harness in Harness.allCases {
                do {
                    let peer = try await store.connect(harness)
                    let reply = try await peer.request("thread/list", ["archived": true, "limit": 100, "searchTerm": query])
                    found += (reply["data"] as? [JSONObject] ?? []).compactMap { DesktopSession($0, harness: harness) }
                } catch { continue }
            }
            if !Task.isCancelled { archived = found.sorted { $0.updatedAt > $1.updatedAt } }
        case .actions, .projects: break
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
                    if !chat.active && !store.busy && !store.sending {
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
            let local = store.sessions.filter { query.isEmpty || ($0.title + $0.cwd).localizedCaseInsensitiveContains(query) }
            let ids = Set(local.map(\.id))
            let chats = (local + matches.filter { !ids.contains($0.id) }).sorted { $0.updatedAt > $1.updatedAt }
            for chat in chats.filter({ store.archivedAt[$0.id] == nil }).prefix(category == .all ? 5 : 100) {
                let detail = store.projects.first { $0.id == chat.projectID }?.name ?? (chat.cwd.isEmpty ? chat.harness.title : URL(fileURLWithPath: chat.cwd).lastPathComponent)
                add("Chats", chat.title, "bubble", detail, id: chat.id, matching: false) { navigation.visit(chat, store: store) }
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
        if category == .files || category == .text {
            for file in files {
                add(category == .text ? "Matching text" : "Recent files", file.url.lastPathComponent, "doc",
                    file.context, id: file.url.path, matching: false) {
                    navigation.sheet = nil
                    navigation.openFile(PreviewFile(url: file.url, line: file.line))
                }
            }
        }
        if category == .archive {
            for chat in archived {
                add("Archived chats", chat.title, "archivebox", "Restore · \(chat.harness.title)", id: chat.id) {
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
        }
        return rows
    }
}
