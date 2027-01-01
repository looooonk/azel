import AppKit
import SwiftUI

struct ComposerView: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.desktopMotion) private var motion
    @State private var open: Popover?
    @State private var dictationRequest = 0
    var showAgents: () -> Void = {}
    var windowHeight: CGFloat = .infinity
    @State private var composerWidth: CGFloat = 736
    @State private var plugins: [ComposerPlugin] = []
    @State private var goalsEnabled = false

    private struct MenuSource: Equatable {
        let peer: ObjectIdentifier
        let directory: String
    }

    private var menuSource: MenuSource? {
        guard store.harness == .codex, !store.models.isEmpty, let peer = store.peers[.codex] else { return nil }
        return MenuSource(peer: ObjectIdentifier(peer), directory: store.cwd)
    }

    private enum Popover { case project, agents, harness, add, goal, model }
    private func showing(_ popover: Popover) -> Binding<Bool> {
        Binding(get: { open == popover }, set: { if !$0 && open == popover { open = nil } })
    }
    private var isExisting: Bool { store.selected != nil || store.busy || store.loading }
    private var model: ModelChoice? { store.models.first { $0.id == store.model } }
    // Reserve space for the running turn's actions even when a queue and
    // attachments are both visible above a multiline draft.
    private var short: Bool {
        windowHeight < 640 && (store.approval != nil || (!store.queue.isEmpty && !store.attachments.isEmpty))
    }
    private var compact: Bool { composerWidth < (store.planMode ? 511 : 435) }

    var body: some View {
        let source = menuSource
        VStack(spacing: -8) {
            if !store.queue.isEmpty { ComposerQueue(visibleRows: short ? 1 : 4).id(store.selectionVersion) }
            if store.selected == nil { projectStrip }
            else if let goal = store.goal {
                ComposerGoalBanner(goal: goal, showDetails: { open = .goal })
            }

            VStack(alignment: .leading, spacing: 7) {
                if let edit = store.editingPrompt {
                    PromptEditor(edit: edit).id(edit.id)
                } else {
                    draft
                }
            }
            .padding(8).padding(.top, 4)
            .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(PanelColor.line.opacity(0.85)) }
            .dropDestination(for: URL.self) { urls, _ in
                guard store.editingPrompt == nil else { return false }
                store.addComposerFiles(urls)
                return !urls.isEmpty
            }
            .shadow(color: .black.opacity(0.055), radius: 7, y: 2)
            .background {
                GeometryReader { proxy in
                    Color.clear.onAppear { composerWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in composerWidth = width }
                }
            }
            .azelPopup(isPresented: showing(.add), edge: .above) {
                ComposerAddMenu(plugins: plugins, goalsEnabled: goalsEnabled, showGoal: { open = .goal }, close: { open = nil })
                    .frame(width: composerWidth)
            }
            .azelPopup(isPresented: showing(.goal), edge: .above) {
                ComposerGoalEditor(close: { open = nil }).frame(width: composerWidth)
            }
        }
        // Fade in a new strip, but never blend two drafts or two sets
        // of queued instructions when switching conversations.
        .animation(store.goal == nil ? nil : motion, value: store.goal != nil)
        .animation(store.queue.isEmpty ? nil : motion, value: store.queue.isEmpty)
        .transaction(value: store.selectionVersion) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onChange(of: store.selectionVersion) { _, _ in open = nil }
        .onChange(of: store.harness) { _, _ in open = nil }
        // Goal support belongs to the connection. Plugins also depend on
        // the directory, and neither list should wait for the other.
        .task(id: source?.peer) {
            guard !Task.isCancelled else { return }
            goalsEnabled = false
            guard source != nil else { return }
            let supported = try? await store.goalsEnabled()
            if !Task.isCancelled { goalsEnabled = supported == true }
        }
        .task(id: source) {
            guard !Task.isCancelled else { return }
            plugins = []
            guard let source else { return }
            let catalog = try? await store.installedPlugins(in: source.directory)
            if !Task.isCancelled { plugins = catalog ?? [] }
        }
    }

    @ViewBuilder private var draft: some View {
        if short && !store.attachments.isEmpty && !store.mentions.isEmpty {
            HStack(spacing: 5) {
                ComposerImageStrip(sideLength: 44)
                    .frame(width: min(52 * CGFloat(store.attachments.count), composerWidth / 2))
                mentions
            }
        } else {
            if !store.attachments.isEmpty { ComposerImageStrip(sideLength: short ? 44 : ComposerImageStrip.side) }
            if !store.mentions.isEmpty { mentions }
        }
        ComposerField(dictationRequest: dictationRequest)
        HStack(spacing: 2) {
            SymbolButton(title: "Add to message", symbol: "plus", active: open == .add, side: 26) { open = .add }

            if store.selected != nil { agentButton }
            HStack(spacing: 0) {
                if store.planMode {
                    Button { store.planMode = false } label: {
                        if compact { Image(systemName: "checklist").frame(width: 26, height: 25) }
                        else { Label("Plan mode", systemImage: "checklist").font(DesktopFont.caption).padding(.horizontal, 5) }
                    }.buttonStyle(HoverButtonStyle(active: true)).disabled(store.loading)
                    .accessibilityLabel("Turn off Plan mode").azelHelp("Turn off Plan mode")
                }
            }
            .animation(store.planMode ? motion : nil, value: store.planMode)
            PermissionPicker(edge: .above, compact: compact)
                .azelHelp(store.permission)
            Spacer(minLength: 2)
            Button { open = .model } label: {
                HStack(spacing: 3) {
                    if store.modelPending {
                        Skeleton { SkeletonBar(width: 104, height: 8) }
                    } else {
                        if store.fastMode { BrandMark.image(BrandMark.filledBolt, size: 12).offset(y: 1) }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 3) {
                                Text(model?.name ?? "Model")
                                if !store.effort.isEmpty { Text(effortName(store.effort)).foregroundStyle(.secondary) }
                            }.fixedSize()
                            Text(model?.name ?? "Model").lineLimit(1)
                        }
                    }
                }.font(DesktopFont.font(size: 12)).padding(.horizontal, 6).frame(height: 25)
            }.buttonStyle(HoverButtonStyle()).focusEffectDisabled()
                .accessibilityLabel(store.modelPending ? "Model and effort, loading" : "Model and effort, \(model?.name ?? "Model"), \(effortName(store.effort))")
                .disabled(store.models.isEmpty || store.loading)
                .azelPopup(isPresented: showing(.model), edge: .above, trailing: true) { ModelPopover() }
            Button { dictationRequest += 1 } label: {
                Image(systemName: "mic").font(.system(size: 14)).frame(width: 26, height: 26)
            }
            .buttonStyle(HoverButtonStyle(radius: 13))
            .accessibilityLabel("Dictate").azelHelp("Dictate ⇧⌘D")
            .keyboardShortcut("d", modifiers: [.command, .shift])
            ComposerDeliveryButtons()
        }
        .animation(motion, value: store.fastMode)
    }

    private var mentions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(store.mentions) { plugin in
                    Button {
                        store.mentions.removeAll { $0.id == plugin.id }
                    } label: {
                        HStack(spacing: 4) {
                            ComposerPluginIcon(plugin: plugin)
                            Text(plugin.title)
                            Image(systemName: "xmark").font(.caption2)
                        }.padding(.horizontal, 7).frame(height: 24)
                    }.buttonStyle(HoverButtonStyle(active: true))
                        .accessibilityLabel("Remove \(plugin.title)")
                }
            }
        }
        .frame(height: 24)
    }

    private var agentButton: some View {
        let run = store.selected.flatMap { store.agentRuns[$0.id] }
        let count = run.map { run in
            run.record.slots.filter { store.activity.agents[run.record.key($0)] != nil }.count
        } ?? store.agentPlan.count
        let off = run.map { $0.record.slots.isEmpty } ?? (store.agentPlan.mode == .disabled)
        let title = off ? "Subagents off" : count > 0 ? "Subagents \(count)" : "Subagents"
        let inspecting = run != nil && count > 0
        return Button {
            if inspecting { showAgents() }
            else { open = .agents }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: off ? "person.slash" : "person.2")
                if !isExisting && composerWidth > 480 { Text(title) }
                else if count > 0 { Text("\(count)").monospacedDigit() }
            }.lineLimit(1).font(DesktopFont.font(size: 12)).padding(.horizontal, 6).frame(height: 25)
        }.buttonStyle(HoverButtonStyle(active: open == .agents))
            .foregroundStyle(.secondary)
            .azelPopup(isPresented: showing(.agents), edge: .above) { AgentPicker(plan: Bindable(store).agentPlan, scope: .message) }
            .accessibilityLabel(title).azelHelp(title)
            .disabled(!inspecting && (store.busy || store.sending || store.loading || store.editingPrompt != nil))
    }

    private var projectStrip: some View {
        HStack(spacing: 4) {
            Button { open = .project } label: {
                HStack(spacing: 5) {
                    if let project = store.currentProject {
                        ProjectGlyph(project: project)
                        Text(project.name)
                    } else {
                        Image(systemName: "folder")
                        Text("Choose project")
                    }
                }
                .lineLimit(1).font(DesktopFont.font(size: 12))
                .padding(.horizontal, 6).frame(height: 25)
            }
            .buttonStyle(HoverButtonStyle(active: open == .project))
            .foregroundStyle(store.currentProject == nil ? .secondary : .primary)
            .azelPopup(isPresented: showing(.project), edge: .above) { ProjectPicker(close: { open = nil }) }
            .disabled(isExisting)
            agentButton
            Spacer(minLength: 4)
            Button { open = .harness } label: {
                HStack(spacing: 5) {
                    BrandMark.harness(store.harness)
                    Text(store.harness.title)
                }.font(DesktopFont.font(size: 12)).padding(.horizontal, 6).frame(height: 25)
            }.buttonStyle(HoverButtonStyle(active: open == .harness))
                .azelPopup(isPresented: showing(.harness), edge: .above, trailing: true) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Harness").font(DesktopFont.caption).foregroundStyle(.secondary).padding(7)
                        ForEach(Harness.allCases) { harness in
                            PopupMenuButton(selected: harness == store.harness) {
                                store.setHarness(harness); open = nil
                            } label: {
                                HStack(spacing: 8) {
                                    BrandMark.harness(harness)
                                    Text(harness.title); Spacer()
                                    if harness == store.harness { Image(systemName: "checkmark").font(.caption) }
                                }.padding(7)
                            }.buttonStyle(HoverButtonStyle())
                        }
                    }.padding(5).frame(width: 190)
                }
                .azelHelp("Switch harness ⇧⇥")
                .disabled(isExisting)
        }
        .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 11)
        .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 12)
    }

}

private struct ProjectPicker: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(DesktopPreferences.self) private var prefs
    @State private var query = ""
    @State private var searchID = UUID()
    let close: () -> Void
    private var matches: [DesktopProject] {
        store.projects.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }
    private var showsNoProject: Bool {
        store.currentProject != nil && (query.isEmpty || "No project".localizedCaseInsensitiveContains(query))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Search projects", text: $query).textFieldStyle(.plain)
                    .modifier(PopupKeyboardControl(id: searchID, search: true))
                    .onSubmit {
                        if showsNoProject { choose(nil) }
                        else if let project = matches.first { choose(project) }
                    }
            }.padding(8)
            Divider()
            PopupScrollView(limit: 190) {
                VStack(spacing: 1) {
                    if matches.isEmpty && !showsNoProject {
                        Text(query.isEmpty ? "No projects" : "No matching projects")
                            .foregroundStyle(.secondary).padding(7)
                    }
                    if showsNoProject {
                        SelectRow(title: "No project", symbol: "laptopcomputer") { choose(nil) }
                    }
                    ForEach(matches) { project in
                        PopupMenuButton(selected: store.currentProject?.id == project.id) { choose(project) } label: {
                            HStack {
                                ProjectGlyph(project: project); Text(project.name)
                                if let root = project.roots.first {
                                    Text(URL(fileURLWithPath: root).lastPathComponent).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if store.currentProject?.id == project.id { Image(systemName: "checkmark") }
                            }.lineLimit(1).padding(7)
                        }.buttonStyle(HoverButtonStyle())
                    }
                }
            }.scrollIndicators(.hidden)
            Divider()
            if store.currentProject == nil {
                SelectRow(title: "Choose working folder…", symbol: "folder", subtitle: shortPath(store.cwd)) {
                    close()
                    navigation.filePicker = FileSelection(folder: store.cwd) { urls in
                        if let folder = urls.first { store.cwd = folder.path }
                    }
                }
            }
            SelectRow(title: "New project", symbol: "plus") { close(); navigation.sheet = .createProject }
        }.padding(5).frame(width: 295)
    }
    private func choose(_ project: DesktopProject?) {
        store.draftProjectID = project?.id
        store.cwd = project?.roots.first ?? prefs.defaultDirectory
        navigation.composerFocus += 1
        close()
    }
}
