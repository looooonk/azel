import AppKit
import SwiftUI

struct ProjectRow: View {
    enum Panel { case actions, context, createSection, archive, remove }

    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(\.desktopMotion) private var motion
    let project: DesktopProject
    let sessions: [DesktopSession]
    private var expanded: Bool { navigation.expandedProjects.contains(project.id) }
    @State private var showAll = false
    @Binding var hoveredProject: String?
    let drag: ProjectDrag
    private var hover: Bool { hoveredProject == project.id && drag.source == nil }
    @State private var menu = false
    @State private var panel = Panel.actions
    @State private var sectionName = ""
    @State private var sectionsShown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                Button(action: toggle) {
                    HStack(spacing: 7) {
                        ProjectGlyph(project: project)
                        Text(project.name).lineLimit(1)
                        Spacer(minLength: 0)
                        if !hover && !menu {
                            if let prompt = sessions.lazy.compactMap({ store.pendingPrompt(for: $0) }).first {
                                InputRequestMark(prompt: prompt)
                            } else if sessions.contains(where: \.active) { LoadingOrbit(compact: true) }
                            else if sessions.contains(where: { store.unread.contains($0.id) }) { UnreadDot() }
                            else if prefs.isPinned(project.id) { Image(systemName: "pin").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }.padding(.leading, 8).padding(.trailing, hover || menu ? 47 : 8)
                        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("\(project.name), \(project.members.count) chats").accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
            .overlay {
                ProjectHeaderInput(id: project.id, drag: drag, toggle: toggle) { target in
                    Task { await store.moveProject(project.id, relativeTo: target.id, placement: target.placement, prefs: prefs) }
                }.accessibilityHidden(true)
            }
            .overlay(alignment: .trailing) {
                if hover || menu {
                    HStack(spacing: 0) {
                        SymbolButton(title: "Project actions", symbol: "ellipsis", active: menu, side: 24) {
                            panel = .actions; sectionsShown = false; menu = true
                        }.azelPopup(isPresented: $menu) { actions }
                        SymbolButton(title: "New chat in \(project.name)", symbol: "square.and.pencil", side: 23) {
                            navigation.newChat(project, store: store, prefs: prefs)
                        }.disabled(!store.canChangeChat)
                    }.transition(.identity)
                }
            }
            .background(hover || menu ? PanelColor.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
            .onHover { inside in
                if inside { hoveredProject = project.id }
                else if hoveredProject == project.id { hoveredProject = nil }
            }
            .onSecondaryClick { panel = .context; sectionsShown = false; menu = true }
            .azelHoverPanel(edge: .beside, interactive: true, popup: menu || drag.source != nil) { details.panelSurface() }
            .accessibilityAction(named: "Project actions") { panel = .actions; sectionsShown = false; menu = true }
            .accessibilityAction(named: "Edit project", edit)
            .accessibilityAction(named: "New chat in project") { navigation.newChat(project, store: store, prefs: prefs) }

            if expanded {
                ForEach(sessions.prefix(showAll ? sessions.count : 5)) { session in ChatRow(session: session).padding(.leading, 21) }
                if sessions.isEmpty {
                    Button("New chat") { navigation.newChat(project, store: store, prefs: prefs) }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary).disabled(!store.canChangeChat)
                        .padding(.leading, 31).frame(height: 27)
                } else if sessions.count > 5 {
                    Button(showAll ? "Show less" : "Show more") { withAnimation(motion) { showAll.toggle() } }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary).padding(.leading, 31).frame(height: 27)
                }
            }
        }
        .opacity(drag.source == project.id ? 0.45 : 1)
        .overlay(alignment: drag.target?.placement == .before ? .top : .bottom) {
            if drag.target?.id == project.id {
                Capsule().fill(prefs.accent).frame(height: 2).allowsHitTesting(false)
            }
        }
    }

    private func toggle() {
        withAnimation(motion) {
            if expanded { navigation.expandedProjects.remove(project.id) }
            else { navigation.expandedProjects.insert(project.id) }
        }
    }

    private func edit() {
        menu = false
        navigation.sheet = .editProject(project)
    }

    private var details: some View {
        let active = sessions.filter(\.active).count
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                ProjectGlyph(project: project)
                Text(project.name).fontWeight(.medium).lineLimit(1)
                Spacer()
                SymbolButton(title: prefs.isPinned(project.id) ? "Unpin" : "Pin", symbol: "pin", side: 22) { prefs.togglePin(project.id) }
            }.padding(.horizontal, 7)
            Label("\(project.members.count) chats" + (active == 0 ? "" : " · \(active) active"), systemImage: "bubble")
                .foregroundStyle(.secondary).padding(.horizontal, 7).padding(.bottom, 4)
            if !project.roots.isEmpty {
                Divider()
                ForEach(project.roots, id: \.self) { path in
                    SelectRow(title: shortPath(path), symbol: "folder") { reveal(path) }
                }
            }
            Divider()
            SelectRow(title: "Edit project", symbol: "gearshape", action: edit)
        }.font(DesktopFont.font(size: 12)).padding(5).frame(width: 292)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 1) {
            switch panel {
            case .actions, .context:
                SelectRow(title: prefs.isPinned(project.id) ? "Unpin" : "Pin", symbol: "pin") { prefs.togglePin(project.id); menu = false }
                SelectRow(title: panel == .context ? "Project settings" : "Edit", symbol: "gearshape", action: edit)
                Divider()
                SelectRow(title: "Section", symbol: "list.bullet", selected: sectionsShown) { sectionsShown = true }
                    .onHover { if $0 { sectionsShown = true } }
                    .azelPopup(isPresented: $sectionsShown, edge: .beside) {
                        sectionChoices.padding(5).frame(width: 200)
                    }
                if panel == .actions, let path = project.roots.first {
                    SelectRow(title: "Reveal in Finder", symbol: "folder") { menu = false; reveal(path) }
                }
                if panel == .actions {
                    SelectRow(title: "Archive chats", symbol: "archivebox") { panel = .archive }.disabled(project.members.isEmpty)
                }
                Divider()
                SelectRow(title: "Remove local project", symbol: "xmark") { panel = .remove }
            case .createSection:
                TextField("Section name", text: $sectionName).azelInput().onSubmit { createSection() }.padding(5)
                SelectRow(title: "Create section", symbol: "plus", action: createSection)
                    .disabled(sectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case .archive, .remove:
                Text(panel == .archive ? "Archive this project’s chats?" : "Remove this local project?")
                    .fontWeight(.medium).padding(6)
                Text(panel == .archive ? "The chats will move to the archive." : "Chats and folders stay on this Mac.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
                SelectRow(title: panel == .archive ? "Archive chats" : "Remove project", symbol: panel == .archive ? "archivebox" : "minus.circle") {
                    if panel == .archive { store.archive(project.members) } else { store.removeProject(project) }
                    menu = false
                }
                SelectRow(title: "Cancel") { menu = false }
            }
        }.padding(5).frame(width: 228)
    }

    private var sectionChoices: some View {
        VStack(spacing: 1) {
            if prefs.sidebarOptions.assignment[project.id] != nil {
                SelectRow(title: "No section", symbol: "minus") { assignSection(nil) }
            }
            if prefs.sidebarOptions.sections.count > 9 {
                ScrollViewReader { reader in
                    ScrollView { VStack(spacing: 1) { sectionRows } }
                        .frame(height: 270)
                        .onAppear {
                            if let current = prefs.sidebarOptions.assignment[project.id] {
                                reader.scrollTo(current, anchor: .center)
                            }
                        }
                }
            } else {
                sectionRows
            }
            SelectRow(title: "New section…", symbol: "plus") { sectionName = ""; panel = .createSection }
        }
    }

    private var sectionRows: some View {
        ForEach(prefs.sidebarOptions.sections, id: \.self) { section in
            SelectRow(title: section, selected: prefs.sidebarOptions.assignment[project.id] == section) {
                assignSection(section)
            }.id(section)
        }
    }

    private func createSection() {
        let name = sectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if !prefs.sidebarOptions.sections.contains(name) { prefs.sidebarOptions.sections.append(name) }
        assignSection(name)
    }

    private func assignSection(_ name: String?) {
        prefs.sidebarOptions.assignment[project.id] = name
        menu = false
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
