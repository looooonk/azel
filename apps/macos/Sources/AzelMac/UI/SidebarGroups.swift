import AppKit
import SwiftUI

struct ProjectSidebar: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.desktopMotion) private var motion
    @State private var filter: Harness?
    @State private var recentLimit = 20
    @State private var sidebarDate = Date.now
    @State private var projectListVisible = true
    @State private var recentsVisible = true
    @State private var expandedHarnesses: Set<Harness> = []
    @State private var organize = false
    @State private var organizedSubmenu: String?
    @State private var hoveringHeader = false
    @State private var hoveredProject: String?

    private var chats: [DesktopSession] {
        let list = filter.map { source in store.sessions.filter { $0.harness == source } } ?? store.sessions
        let ordered = prefs.sidebarOptions.ordered(list)
        var pinned: [DesktopSession] = []
        var rest: [DesktopSession] = []
        for chat in ordered {
            if prefs.isPinned(chat.id) { pinned.append(chat) }
            else { rest.append(chat) }
        }
        return pinned + rest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                PopupButton(title: "Filter chats by harness") {
                    HStack(spacing: 5) {
                        Text(filter?.title ?? "Azel").font(DesktopFont.font(size: 17, weight: .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 8)).foregroundStyle(.secondary)
                    }.padding(4)
                } rows: { dismiss in
                    SelectRow(title: "All harnesses", selected: filter == nil) { filter = nil; dismiss() }
                    ForEach(Harness.allCases) { harness in
                        SelectRow(title: harness.title, selected: filter == harness) { filter = harness; dismiss() }
                    }
                }
                Spacer()
                SymbolButton(title: "Priority chats", symbol: "line.3.horizontal.decrease", active: prefs.sidebarOptions.priority, side: 25) {
                    withAnimation(motion) { prefs.sidebarOptions.priority.toggle() }
                }.foregroundStyle(prefs.sidebarOptions.priority ? prefs.accent : .secondary)
                SymbolButton(title: "Search chats \(prefs.shortcut(.search).label)", symbol: "magnifyingglass", side: 25) { navigation.sheet = .search }
                    .foregroundStyle(.secondary)
            }.padding(.horizontal, 10).frame(height: 35)
            Button(action: newChat) {
                Label("New chat", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).frame(height: 30)
            }.buttonStyle(HoverButtonStyle()).padding(.horizontal, 7).disabled(!store.canChangeChat)

            ScrollViewReader { scroll in
                ScrollView {
                    // Keep the top of the document measured during a rubber-band
                    // scroll. Lazy height corrections here can reset the pull.
                    VStack(alignment: .leading, spacing: 1) {
                        if prefs.sidebarOptions.priority { priorityList }
                        else {
                            HStack(spacing: 2) {
                                collapseHeader("Projects", open: $projectListVisible)
                                Spacer()
                                SymbolButton(title: "Organize sidebar", symbol: "slider.horizontal.3",
                                             active: organize, side: 22, glyphVisible: hoveringHeader || organize) {
                                    organizedSubmenu = nil; organize.toggle()
                                }.azelPopup(isPresented: $organize) { organizationMenu }
                                SymbolButton(title: "New project", symbol: "plus", side: 22, glyphVisible: hoveringHeader || organize) {
                                    navigation.sheet = .createProject
                                }
                            }.padding(.leading, 9).padding(.trailing, 4).padding(.top, 14).onHover { hoveringHeader = $0 }
                            if projectListVisible { groupedProjects }
                            if prefs.sidebarOptions.grouping == .project {
                                HStack(spacing: 2) {
                                    collapseHeader(filter.map { "Recents · \($0.title)" } ?? "Recents", open: $recentsVisible)
                                    Spacer()
                                    Button { store.refresh() } label: {
                                        Image(systemName: "arrow.clockwise").font(.system(size: 10.5)).frame(width: 22, height: 22)
                                    }.buttonStyle(HoverButtonStyle()).accessibilityLabel("Refresh chats").azelHelp("Refresh chats \(prefs.shortcut(.refresh).label)")
                                    SymbolButton(title: "New chat \(prefs.shortcut(.newChat).label)", symbol: "square.and.pencil",
                                                 side: 22, action: newChat)
                                        .imageScale(.small)
                                        .disabled(!store.canChangeChat)
                                }.padding(.leading, 9).padding(.trailing, 4).padding(.top, 17)
                                if recentsVisible { chatList(chats, from: filter) }
                            }
                        }
                    }.padding(.horizontal, 7).padding(.bottom, 12)
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .scrollIndicators(.hidden)
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in sidebarDate = .now }
                .task(id: navigation.focusedProjectID) {
                    guard let id = navigation.focusedProjectID else { return }
                    projectListVisible = true
                    filter = nil
                    await Task.yield()
                    withAnimation(motion) { scroll.scrollTo(id, anchor: .center) }
                    navigation.focusedProjectID = nil
                }
            }
        }
    }

    private func newChat() {
        navigation.newChat(nil, store: store, prefs: prefs)
    }

    private func collapseHeader(_ title: String, open: Binding<Bool>) -> some View {
        Button { withAnimation(motion) { open.wrappedValue.toggle() } } label: {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right").font(.system(size: 8))
            }.font(DesktopFont.caption).foregroundStyle(.secondary).frame(height: 22)
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var groupedProjects: some View {
        switch prefs.sidebarOptions.grouping {
        case .project where store.pendingLists.contains(.projects):
            SidebarSkeleton(rows: 3, kind: .project)
        case .project:
            let options = prefs.sidebarOptions
            let grouped = Dictionary(grouping: chats, by: \.projectID)
            let ordered = store.projects.filter { prefs.isPinned($0.id) } + store.projects.filter { !prefs.isPinned($0.id) }
            ForEach([""] + options.sections, id: \.self) { section in
                let group = ordered.filter { (options.assignment[$0.id] ?? "") == section }
                if !section.isEmpty && !group.isEmpty { Text(section).font(DesktopFont.caption).foregroundStyle(.secondary).padding(.leading, 9).padding(.top, 7) }
                ForEach(group) { project in
                    ProjectRow(project: project, sessions: grouped[project.id] ?? [], hoveredProject: $hoveredProject).id(project.id)
                }
            }
            if ordered.isEmpty {
                SelectRow(title: "Add project", symbol: "folder.badge.plus") { navigation.sheet = .createProject }
            }
        case .connection:
            ForEach(Harness.allCases.filter { filter == nil || filter == $0 }) { source in
                let open = Binding(get: { expandedHarnesses.contains(source) }, set: { expanded in
                    if expanded { expandedHarnesses.insert(source) } else { expandedHarnesses.remove(source) }
                })
                collapseHeader(source.title, open: open).padding(.horizontal, 8)
                if open.wrappedValue { chatList(chats.filter { $0.harness == source }, from: source) }
            }
        case .list:
            chatList(chats, from: filter)
        }
    }

    /// Whether the first chat list of a harness shown under `source` (all harnesses when nil) hasn't arrived.
    private func listingChats(from source: Harness?) -> Bool {
        Harness.allCases.contains { (source == nil || source == $0) && store.pendingLists.contains(.chats($0)) }
    }

    @ViewBuilder private var priorityList: some View {
        if listingChats(from: filter) {
            SidebarSkeleton(rows: 6, kind: .preview).padding(.top, 13)
        } else {
            let groups = PriorityChats(chats, now: sidebarDate, pinned: prefs.isPinned)
            prioritySection("Priority", sessions: groups.priority)
            prioritySection("Today", sessions: groups.today)
            prioritySection("Yesterday", sessions: groups.yesterday)
            prioritySection("Earlier", sessions: groups.earlier)
            chatListFooter(count: groups.largestSection, from: filter)
        }
    }

    @ViewBuilder private func prioritySection(_ title: String, sessions: [DesktopSession]) -> some View {
        if !sessions.isEmpty {
            Text(title).font(DesktopFont.caption).foregroundStyle(.secondary).padding(.leading, 9).padding(.top, 13)
            chatRows(sessions, preview: true)
        }
    }

    /// Chat rows, or skeleton rows while `listing`. Waiting for every harness in view keeps a
    /// faster harness's chats from appearing first and then being reordered.
    @ViewBuilder private func chatList(_ sessions: [DesktopSession], from source: Harness?) -> some View {
        if listingChats(from: source) {
            SidebarSkeleton(rows: 8, kind: .chat)
        } else {
            chatRows(sessions)
            chatListFooter(count: sessions.count, from: source)
        }
    }

    @ViewBuilder private func chatRows(_ sessions: [DesktopSession], preview: Bool = false) -> some View {
        let visible = sessions.prefix(recentLimit)
        ForEach(visible.prefix(20)) { session in ChatRow(session: session, preview: preview) }
        if visible.count > 20 {
            // Keep additional pages lazy even after many “Show more” clicks.
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(visible.dropFirst(20)) { session in ChatRow(session: session, preview: preview) }
            }
        }
    }

    @ViewBuilder private func chatListFooter(count: Int, from source: Harness?) -> some View {
        if count > recentLimit || store.hasMore(from: source) {
            Button("Show more") {
                if recentLimit >= count { store.loadMore(from: source) }
                recentLimit += 30
            }.buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary).padding(8)
        }
        if count == 0 && !store.loading { Text("No recent chats").foregroundStyle(.tertiary).padding(8) }
    }

    private var organizationMenu: some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(spacing: 1) {
                SelectRow(title: "Organize sidebar", symbol: "sidebar.left", selected: organizedSubmenu == "group") {
                    organizedSubmenu = "group"
                }.onHover { if $0 { organizedSubmenu = "group" } }
                SelectRow(title: "Sort chats by", symbol: "arrow.up.arrow.down", selected: organizedSubmenu == "sort") {
                    organizedSubmenu = "sort"
                }.onHover { if $0 { organizedSubmenu = "sort" } }
            }.frame(width: 153)
            if let organizedSubmenu {
                Divider()
                VStack(spacing: 1) {
                    if organizedSubmenu == "group" {
                        ForEach(SidebarOptions.Grouping.allCases, id: \.self) { choice in
                            SelectRow(title: choice.rawValue, selected: prefs.sidebarOptions.grouping == choice) {
                                prefs.sidebarOptions.grouping = choice; organize = false
                            }
                        }
                    } else {
                        ForEach(SidebarOptions.Sort.allCases, id: \.self) { choice in
                            SelectRow(title: choice.rawValue, selected: prefs.sidebarOptions.sort == choice) {
                                prefs.sidebarOptions.sort = choice; organize = false
                            }
                        }
                    }
                }.frame(width: 154)
            }
        }.fixedSize().padding(5)
    }
}

/// Sidebar rows in the geometry of project and chat rows while their first lists load.
private struct SidebarSkeleton: View {
    enum Kind { case project, chat, preview }
    private static let fractions: [CGFloat] = [0.74, 0.52, 0.86, 0.63, 0.45, 0.79, 0.58, 0.68]

    let rows: Int
    let kind: Kind

    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(0..<rows, id: \.self) { index in
                    let fraction = Self.fractions[index % Self.fractions.count]
                    HStack(spacing: 7) {
                        if kind == .project { SkeletonBar(width: 13, height: 13, radius: 4).frame(width: 16) }
                        VStack(alignment: .leading, spacing: 8) {
                            SkeletonBar(fraction: fraction, height: 8)
                            if kind == .preview { SkeletonBar(fraction: min(1, fraction + 0.15), height: 6) }
                        }
                    }
                    .padding(.leading, kind == .project ? 8 : 9).padding(.trailing, 28)
                    .frame(height: kind == .preview ? 45 : kind == .project ? 30 : 29)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind == .project ? "Loading projects" : "Loading chats")
    }
}
