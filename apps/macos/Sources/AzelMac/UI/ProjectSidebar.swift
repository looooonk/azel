import AppKit
import SwiftUI

struct ProjectSidebar: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    @EnvironmentObject private var prefs: DesktopPreferences
    @State private var filter: Harness?
    @State private var recentLimit = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Azel").font(DesktopFont.font(size: 17, weight: .semibold))
                Spacer()
                PopupButton(title: "Filter chats by harness", trailing: true) {
                    Image(systemName: "line.3.horizontal.decrease").frame(width: 24, height: 26)
                } rows: { dismiss in
                    SelectRow(title: "All harnesses", selected: filter == nil) { filter = nil; navigation.sheet = nil }
                    ForEach(Harness.allCases) { harness in
                        SelectRow(title: harness.title, selected: filter == harness) { filter = harness; navigation.sheet = nil }
                    }
                }
                .tint(filter == nil ? .secondary : prefs.accent).foregroundStyle(.secondary)
                .accessibilityLabel("Filter chats by harness").azelHelp("Filter chats by harness")
                SymbolButton(title: "Search chats", symbol: "magnifyingglass", side: 25) { navigation.sheet = .search }
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).frame(height: 35)
            Button { navigation.newChat(nil, store: store, prefs: prefs) } label: {
                Label("New chat", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).frame(height: 30)
            }.buttonStyle(HoverButtonStyle()).padding(.horizontal, 7)
                .disabled(store.sending)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text("Projects").foregroundStyle(.secondary)
                        Spacer()
                        SymbolButton(title: "New project", symbol: "plus", side: 22) { navigation.sheet = .createProject }
                    }.padding(.leading, 9).padding(.trailing, 4).padding(.top, 12)
                    let sessions = store.sessions.filter { filter == nil || $0.harness == filter }
                    let projects = store.projects.filter { prefs.isPinned($0.id) } + store.projects.filter { !prefs.isPinned($0.id) }
                    ForEach(projects) { project in
                        ProjectRow(project: project, sessions: sessions.filter { $0.projectID == project.id })
                    }
                    if projects.isEmpty {
                        Button { navigation.sheet = .createProject } label: {
                            Label("Add project", systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        }.buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                    }

                    HStack {
                        Text(filter.map { "Recents · \($0.title)" } ?? "Recents").foregroundStyle(.secondary)
                        Spacer()
                        SymbolButton(title: "Refresh chats", symbol: "arrow.clockwise", side: 22) { store.refresh() }
                    }.padding(.leading, 9).padding(.trailing, 4).padding(.top, 21)
                    ForEach(sessions.prefix(recentLimit)) { session in ChatRow(session: session) }
                    if sessions.count > recentLimit || store.hasMore {
                        Button("Show more") {
                            if recentLimit >= sessions.count { store.loadMore() }
                            recentLimit += 30
                        }.buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary).padding(8)
                    }
                    if sessions.isEmpty, !store.loading {
                        Text("No recent chats").foregroundStyle(.tertiary).padding(8)
                    }
                }.padding(.horizontal, 7).padding(.bottom, 12)
            }
        }
    }
}

private struct ProjectRow: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var navigation: DesktopNavigation
    let project: DesktopProject
    let sessions: [DesktopSession]
    @State private var expanded = false
    @State private var showAll = false
    @State private var hover = false
    @State private var menu = false
    @State private var detail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 7) {
                        if hover && !sessions.isEmpty {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption).frame(width: 16)
                        } else { ProjectGlyph(project: project) }
                        Text(project.name).lineLimit(1)
                        if prefs.isPinned(project.id) { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                        Spacer(minLength: 0)
                    }.frame(height: 30).padding(.leading, 8)
                }.buttonStyle(.plain)
                    .accessibilityLabel("\(project.name), \(sessions.count) chats")
                    .azelHelp(project.roots.map(shortPath).joined(separator: "\n"))
                if hover || menu || detail {
                    SymbolButton(title: "Project actions", symbol: "ellipsis", side: 24) { menu.toggle() }
                    SymbolButton(title: "New chat in \(project.name)", symbol: "square.and.pencil", side: 23) {
                        navigation.newChat(project, store: store, prefs: prefs)
                    }.disabled(store.sending)
                }
            }
            .background(hover || menu ? PanelColor.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
            .onHover { hover = $0 }
            .onSecondaryClick { menu = true }
            .azelPopup(isPresented: $menu, edge: .beside) { projectMenu }
            .accessibilityAction(named: "Edit project") { navigation.sheet = .editProject(project) }
            .accessibilityAction(named: "New chat in project") { navigation.newChat(project, store: store, prefs: prefs) }
            .azelPopup(isPresented: $detail, edge: .beside) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(project.name, systemImage: "folder").fontWeight(.semibold)
                    Text("\(sessions.count) loaded chats").foregroundStyle(.secondary)
                    Divider()
                    ForEach(project.roots, id: \.self) { root in
                        Button { reveal(root) } label: { Label(shortPath(root), systemImage: "folder") }.buttonStyle(.plain)
                    }
                    SelectRow(title: "Edit project", symbol: "gearshape") {
                        detail = false
                        navigation.sheet = .editProject(project)
                    }
                }.padding(12).frame(width: 280, alignment: .leading)
            }
            if expanded {
                ForEach(sessions.prefix(showAll ? sessions.count : 5)) { session in
                    ChatRow(session: session).padding(.leading, 21)
                }
                if sessions.isEmpty {
                    Button("New chat") { navigation.newChat(project, store: store, prefs: prefs) }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                        .padding(.leading, 31).frame(height: 27)
                        .disabled(store.sending)
                } else if sessions.count > 5 {
                    Button(showAll ? "Show less" : "Show more") { showAll.toggle() }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                        .padding(.leading, 31).frame(height: 27)
                }
            }
        }
        .onAppear { if store.currentProject?.id == project.id { expanded = true } }
        .onChange(of: store.currentProject?.id) { _, id in if id == project.id { expanded = true } }
    }

    private var projectMenu: some View {
        VStack(spacing: 1) {
            SelectRow(title: "New chat", symbol: "square.and.pencil") {
                menu = false; navigation.newChat(project, store: store, prefs: prefs)
            }.disabled(store.sending)
            SelectRow(title: prefs.isPinned(project.id) ? "Unpin" : "Pin", symbol: "pin") {
                prefs.togglePin(project.id); menu = false
            }
            SelectRow(title: "Edit project", symbol: "gearshape") {
                menu = false; navigation.sheet = .editProject(project)
            }
            SelectRow(title: "Project details", symbol: "info.circle") {
                menu = false
                DispatchQueue.main.async { detail = true }
            }
            if let path = project.roots.first {
                Divider().padding(.vertical, 3)
                SelectRow(title: "Reveal in Finder", symbol: "folder") { menu = false; reveal(path) }
            }
        }.padding(5).frame(width: 180)
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

private struct ChatRow: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    let session: DesktopSession
    @State private var actions = false
    @State private var moving = false
    var body: some View {
        Button {
            store.open(session)
            navigation.settings = nil
        } label: {
            Text(session.title).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).frame(height: 29)
        }
        .buttonStyle(HoverButtonStyle(active: store.selected?.id == session.id))
        .disabled(store.sending)
        .azelHelp("\(session.title)\n\(session.harness.title) · \(shortPath(session.cwd))")
        .onSecondaryClick { moving = false; actions = true }
        .accessibilityAction(named: "Chat actions") { moving = false; actions = true }
        .azelPopup(isPresented: $actions, edge: .beside) {
            VStack(spacing: 1) {
                if moving {
                    SelectRow(title: "No project", selected: session.projectID == nil) { store.assign(session, to: nil); actions = false }
                    ScrollView {
                        VStack(spacing: 1) {
                            ForEach(store.projects) { project in
                                SelectRow(title: project.name, selected: session.projectID == project.id) {
                                    store.assign(session, to: project); actions = false
                                }
                            }
                        }
                    }.frame(height: min(CGFloat(store.projects.count) * 28, 250))
                } else {
                    SelectRow(title: "Move to project", symbol: "folder") { moving = true }
                    SelectRow(title: "Copy chat title", symbol: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.title, forType: .string)
                        actions = false
                    }
                }
            }.padding(5).frame(width: 208)
        }
    }
}

struct ChatSearch: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    @State private var query = ""
    @State private var remoteMatches: [DesktopSession] = []
    @State private var searching = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search chats", text: $query).textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let session = matches.first { open(session) } }
                SymbolButton(title: "Close search", symbol: "xmark", side: 24) { navigation.sheet = nil }
            }.padding(14)
            Divider()
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(matches) { session in
                        SelectRow(title: session.title, symbol: "bubble.left", subtitle: "\(session.harness.title) · \(shortPath(session.cwd))") { open(session) }
                            .disabled(store.sending)
                    }
                    if searching { ProgressView().controlSize(.small).padding(12) }
                    if !searching, matches.isEmpty { Text("No matching chats").foregroundStyle(.secondary).padding(24) }
                    if query.isEmpty, store.hasMore { Button("Load older chats") { store.loadMore() }.padding(8).disabled(store.loading) }
                }.padding(6)
            }
        }.frame(width: 530, height: 360).onAppear { focused = true }
            .task(id: query) {
                remoteMatches = []
                searching = !query.isEmpty
                guard searching else { return }
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                let found = await store.searchSessions(query)
                if !Task.isCancelled { remoteMatches = found; searching = false }
            }
    }
    private var matches: [DesktopSession] {
        let local = store.sessions.filter { query.isEmpty || ($0.title + " " + $0.cwd + " " + $0.harness.title).localizedCaseInsensitiveContains(query) }
        let shown = Set(local.map(\.id))
        return (local + remoteMatches.filter { !shown.contains($0.id) }).sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }
    private func open(_ session: DesktopSession) {
        guard !store.sending else { return }
        navigation.settings = nil
        navigation.sheet = nil
        store.open(session)
    }
}
