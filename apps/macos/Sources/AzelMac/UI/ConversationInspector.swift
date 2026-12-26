import SwiftUI

struct InspectorSummary: View {
    @Environment(DesktopStore.self) private var store
    @Bindable var navigation: InspectorNavigation
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            heading("Changes")
            RepositorySummary(navigation: navigation)
                .id([store.cwd] + (store.currentProject?.roots ?? []))
            if !store.activity.agents.isEmpty {
                heading("Subagents")
                Button { show(.agents) } label: {
                    HStack(spacing: 7) {
                        let agents = store.activity.agents.values.sorted { $0.id < $1.id }
                        let working = agents.filter(\.active)
                        let done = agents.count - working.count
                        HStack(spacing: 2) {
                            ForEach(Array((working.isEmpty ? agents : working).prefix(4))) { AgentMark(agent: $0) }
                        }
                        Text(working.isEmpty ? "\(done) done" : "\(working.count) working")
                        Spacer()
                        if !working.isEmpty && done > 0 { Text("\(done) done").foregroundStyle(.tertiary) }
                    }.padding(6)
                }.buttonStyle(HoverButtonStyle()).linkPointer()
            }
            HStack {
                heading("Sources")
                Spacer()
                SymbolButton(title: "Open sources", symbol: "plus", side: 21) { show(.sources) }
                    .foregroundStyle(.secondary).padding(.top, 7)
            }
            ForEach(store.activity.sources.sortedProviders.prefix(3)) { provider in
                Button { show(.sources, provider: provider.name) } label: {
                    HStack(spacing: 13) {
                        SourceProviderIcon(name: provider.name).frame(width: 16)
                        Text(provider.name).lineLimit(1); Spacer()
                    }.padding(6)
                }.buttonStyle(HoverButtonStyle()).linkPointer()
            }
            Button { show(.sources) } label: {
                HStack(spacing: 13) { InspectorMark.sources.frame(width: 16); Text("View all"); Spacer() }
                    .foregroundStyle(.secondary).padding(6)
            }.buttonStyle(HoverButtonStyle()).linkPointer()
        }.font(DesktopFont.font(size: 12)).padding(.horizontal, 12).padding(.bottom, 8).frame(width: 300)

    }

    private func heading(_ text: String) -> some View {
        Text(text).font(DesktopFont.callout).foregroundStyle(.secondary).padding(.leading, 6).padding(.top, 12)
    }

    private func show(_ page: InspectorTab, provider: String? = nil) {
        navigation.open(page, provider: provider)
    }
}

struct ConversationInspector: View {
    @Environment(DesktopStore.self) private var store
    @Environment(\.desktopMotion) private var motion
    @Bindable var navigation: InspectorNavigation
    var canExpand = true
    @State private var hoveredTab: String?
    private var available: [InspectorTab] {
        store.activity.agents.isEmpty ? [.changes, .sources] : [.changes, .agents, .sources]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(navigation.pages.tabs) { tab in
                                HStack(spacing: 2) {
                                    Button { navigation.pages.selection = tab } label: {
                                        HStack(spacing: 5) { tab.icon; Text(tab.title).lineLimit(1).truncationMode(.middle) }
                                            .padding(.leading, 7).padding(.vertical, 5)
                                    }.buttonStyle(.plain)
                                    Button { navigation.pages.close(tab) } label: {
                                        Image(systemName: "xmark").font(.system(size: 8)).frame(width: 17, height: 21)
                                    }.buttonStyle(HoverButtonStyle())
                                        .opacity(hoveredTab == tab.id || navigation.pages.selection?.id == tab.id ? 1 : 0)
                                        .accessibilityLabel("Close " + tab.title)
                                }
                                .padding(.trailing, 3)
                                .frame(maxWidth: 210)
                                .background(navigation.pages.selection?.id == tab.id ? PanelColor.strip : .clear,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .animation(motion, value: navigation.pages.selection?.id == tab.id)
                                .onHover { inside in if inside { hoveredTab = tab.id } else if hoveredTab == tab.id { hoveredTab = nil } }
                                .id(tab.id)
                            }
                        }
                    }
                    .onChange(of: navigation.pages.selection?.id, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
                Spacer(minLength: 0)
                SymbolButton(title: "New tab ⌘T", symbol: "plus", active: navigation.addingTab, side: 24) {
                    navigation.addingTab.toggle()
                }
                .azelPopup(isPresented: $navigation.addingTab) {
                    VStack(spacing: 1) {
                        ForEach(available) { item in
                            Button { navigation.open(item); navigation.addingTab = false } label: {
                                HStack { item.icon; Text(item.title); Spacer() }.padding(6)
                            }.buttonStyle(HoverButtonStyle())
                        }
                    }.padding(5).frame(width: 170)
                }
                if canExpand {
                    SymbolButton(title: navigation.pages.maximized ? "Restore split view" : "Expand details",
                                 symbol: navigation.pages.maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", side: 24) {
                        navigation.pages.maximized.toggle()
                    }
                }
                SymbolButton(title: "Hide details", symbol: "sidebar.right", side: 24) { navigation.pages.toggleVisibility() }
            }.padding(.horizontal, 8).frame(height: 40)
            Divider()
            Group {
                switch navigation.pages.selection {
                case .agents: agents
                case .changes: ChangeBrowser(cwd: navigation.pages.repository ?? store.cwd).id(navigation.pages.gitRevision)
                case .sources: InspectorSources(action: $navigation.pages.sourceAction, sources: store.activity.sources, provider: $navigation.pages.provider)
                case .file(let file):
                    FilePreview(file: file, cwd: file.workspaceDirectory(in:
                        [store.cwd] + (store.currentProject?.roots ?? []) + [navigation.pages.repository].compactMap { $0 }),
                        lineRequest: navigation.pages.lineRequest)
                        .id(file.id)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .font(DesktopFont.font(size: 12))
        .background(PanelColor.canvas)
    }

    @ViewBuilder private var agents: some View {
                if let agentID = navigation.pages.agentID, let agent = store.activity.agents[agentID], let parent = store.selected {
                    AgentDetail(agent: agent, parent: parent) { navigation.pages.agentID = nil }.id(parent.id + agentID)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            let agents = store.activity.agents.values.sorted { ($0.displayName, $0.id) < ($1.displayName, $1.id) }
                            ForEach([true, false], id: \.self) { active in
                                let group = agents.filter { $0.active == active }
                                if !group.isEmpty {
                                    Text("\(active ? "Active" : "Finished") · \(group.count)").font(DesktopFont.caption).foregroundStyle(.secondary)
                                    ForEach(group) { agent in
                                        Button { navigation.pages.agentID = agent.id } label: {
                                            HStack(alignment: .top, spacing: 9) {
                                                AgentMark(agent: agent)
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(agent.displayName).fontWeight(.medium)
                                                    if let harness = agent.agentHarness {
                                                        Text([harness.title, ModelChoice.displayName(agent.model), effortName(agent.effort), agent.status.capitalized].filter { !$0.isEmpty }.joined(separator: " · "))
                                                            .font(DesktopFont.caption).foregroundStyle(.secondary)
                                                    }
                                                    Text(agent.summary.isEmpty ? agent.status.capitalized : agent.summary)
                                                        .foregroundStyle(.secondary).lineLimit(2)
                                                }
                                                Spacer()
                                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                            }.padding(6)
                                        }.buttonStyle(HoverButtonStyle()).linkPointer()
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                }
    }
}

struct AgentMark: View {
    let agent: DesktopAgent
    var size: CGFloat = 12
    var body: some View {
        let symbols = ["hexagon.fill", "ladybug.fill", "diamond.fill", "seal.fill", "hourglass", "sparkle"]
        let tints: [Color] = [.mint, .pink, .cyan, .yellow, .teal, .purple]
        let index = agent.id.utf8.reduce(0) { ($0 * 31 + Int($1)) % symbols.count }
        Group {
            if let harness = agent.agentHarness { BrandMark.harness(harness, size: size) }
            else { Image(systemName: symbols[index]).font(.system(size: size)).foregroundStyle(tints[index]) }
        }.accessibilityHidden(true)
    }
}

private struct AgentDetail: View {
    @Environment(DesktopStore.self) private var store
    let agent: DesktopAgent
    let parent: DesktopSession
    let back: () -> Void
    @State private var turns: [TranscriptTurn]?
    @State private var error: String?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SymbolButton(title: "All subagents", symbol: "arrow.left", side: 24, action: back)
                AgentMark(agent: agent)
                Text(agent.displayName).fontWeight(.medium); Spacer()
                Text([ModelChoice.displayName(agent.model), agent.effort].filter { !$0.isEmpty }.joined(separator: " · ")).font(DesktopFont.caption).foregroundStyle(.secondary)
            }.padding(8)
            Divider()
            if let run = store.agentRuns[parent.id],
               let slot = run.record.slots.first(where: { run.record.key($0) == agent.id }) {
                if slot.status == .reserved {
                    Text("Waiting for assignment").foregroundStyle(.secondary).padding(8)
                } else if slot.status.active || slot.status == .completed || slot.status == .failed {
                    AgentControls(run: run, slot: slot)
                }
            }
            if !agent.exchanges.isEmpty {
                DisclosureGroup("Messages and results (\(agent.exchanges.count))") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(agent.exchanges, id: \.sequence) { mail in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(mail.from) → \(mail.to) · \(mail.kind)")
                                        .font(DesktopFont.caption).foregroundStyle(.secondary)
                                    Text(mail.text).textSelection(.enabled)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 180)
                }.padding(8)
                Divider()
            }
            SubagentTranscript(agent: agent, turns: turns, cwd: parent.cwd, error: error)
        }.task(id: agent.status) {
            repeat {
                do {
                    let history = try await store.readAgent(agent, parent: parent)
                    guard !Task.isCancelled else { return }
                    let previous = turns ?? []
                    let updated = await Task.detached(priority: .userInitiated) {
                        TranscriptTurn.partition(history, splittingAtRequests: true, reusing: previous)
                    }.value
                    guard !Task.isCancelled else { return }
                    if turns != updated { turns = updated }
                    if error != nil { error = nil }
                } catch {
                    guard !Task.isCancelled else { return }
                    if turns == nil { turns = [] }
                    self.error = error.localizedDescription
                }
                if !agent.active { break }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            } while !Task.isCancelled
        }
    }
}

/// A subagent's conversation below the task it was given, or placeholder turns until its history is read.
struct SubagentTranscript: View {
    let agent: DesktopAgent
    /// A turn can contain thousands of rows before the agent finishes.
    /// Share the main conversation's window, with the task at the top.
    let turns: [TranscriptTurn]?
    let cwd: String
    let error: String?
    @Environment(DesktopPreferences.self) private var prefs
    @State private var window = TranscriptWindow(opensAtTop: true)

    var body: some View {
        GeometryReader { viewport in transcript(size: viewport.size) }
    }

    private func transcript(size: CGSize) -> some View {
        window.viewportHeight = size.height
        let layout = TranscriptWindow.Layout(width: max(1, size.width - 32), textSize: prefs.textSize,
                                             typeface: prefs.conversationTypeface, expandedTools: prefs.expandedTools,
                                             expandedImages: prefs.expandedImages)
        return ScrollView {
            VStack(alignment: .leading, spacing: TranscriptRows.turnSpacing) {
                if let turns {
                    if !agent.summary.isEmpty {
                        Text(agent.summary).foregroundStyle(.secondary)
                            .anchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) {
                                [.init(message: agent.id, block: 0): .init(bounds: $0)]
                            }
                    }
                    TranscriptRows(turns: turns, cwd: cwd, layout: layout)
                    if agent.active && error == nil { ActiveTranscriptLabel(title: "Working") }
                    if let error { Text(error).foregroundStyle(.secondary) }
                } else {
                    TranscriptPlaceholder()
                }
            }
            .environment(\.transcriptWindow, window)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .backgroundPreferenceValue(TranscriptReadingAnchors.self) { anchors in
                GeometryReader { geometry in
                    TopReadingPosition(window: window, width: geometry.size.width,
                                       frames: TranscriptReadingAnchors.frames(anchors, in: geometry))
                }
            }
        }
    }
}
