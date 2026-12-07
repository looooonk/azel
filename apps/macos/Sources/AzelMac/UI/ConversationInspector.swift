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
                }.buttonStyle(HoverButtonStyle())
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
                }.buttonStyle(HoverButtonStyle())
            }
            Button { show(.sources) } label: {
                HStack(spacing: 13) { InspectorMark.sources.frame(width: 16); Text("View all"); Spacer() }
                    .foregroundStyle(.secondary).padding(6)
            }.buttonStyle(HoverButtonStyle())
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
                                .onHover { inside in if inside { hoveredTab = tab.id } else if hoveredTab == tab.id { hoveredTab = nil } }
                                .id(tab.id)
                            }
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
                        }
                    }.onChange(of: navigation.pages.selection?.id) { _, id in if let id { reader.scrollTo(id) } }
                }
                Spacer(minLength: 0)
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
                        [store.cwd] + (store.currentProject?.roots ?? []) + [navigation.pages.repository].compactMap { $0 }))
                        .id(file.id)
                case nil: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .font(DesktopFont.font(size: 12))
        .background(PanelColor.canvas)
        .animation(motion, value: navigation.pages.selection)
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
                                                    Text(agent.summary.isEmpty ? agent.status.capitalized : agent.summary)
                                                        .foregroundStyle(.secondary).lineLimit(2)
                                                }
                                                Spacer()
                                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                            }.padding(6)
                                        }.buttonStyle(HoverButtonStyle())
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
        Image(systemName: symbols[index]).font(.system(size: size)).foregroundStyle(tints[index])
            .accessibilityHidden(true)
    }
}

private struct AgentDetail: View {
    @Environment(DesktopStore.self) private var store
    let agent: DesktopAgent
    let parent: DesktopSession
    let back: () -> Void
    @State private var items: [ChatMessage] = []
    @State private var error: String?
    @State private var readHistory = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SymbolButton(title: "All subagents", symbol: "arrow.left", side: 24, action: back)
                AgentMark(agent: agent)
                Text(agent.displayName).fontWeight(.medium); Spacer()
                Text([ModelChoice.displayName(agent.model), agent.effort].filter { !$0.isEmpty }.joined(separator: " · ")).font(DesktopFont.caption).foregroundStyle(.secondary)
            }.padding(8)
            Divider()
            SubagentTranscript(agent: agent, messages: readHistory ? items : nil, cwd: parent.cwd, error: error)
        }.task(id: agent.status) {
            repeat {
                do {
                    let history = try await store.readAgent(agent, parent: parent)
                    guard !Task.isCancelled else { return }
                    items = history; error = nil
                }
                catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                guard !Task.isCancelled else { return }
                readHistory = true
                if !agent.active { break }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            } while !Task.isCancelled
        }
    }
}

/// A subagent's conversation below the task it was given, or placeholder turns until its history is read.
struct SubagentTranscript: View {
    let agent: DesktopAgent
    /// The conversation so far, or nil until its history is read.
    let messages: [ChatMessage]?
    let cwd: String
    let error: String?

    var body: some View {
        ScrollView {
            // Rows leave their own space below them.
            LazyVStack(alignment: .leading, spacing: 0) {
                if let messages {
                    if !agent.summary.isEmpty {
                        // A row the recovery sees, so a viewport within a long task is never taken for a blank one.
                        Text(agent.summary).foregroundStyle(.secondary)
                            .anchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) {
                                [TranscriptReadingID(message: agent.id, block: -1): $0]
                            }
                            .padding(.bottom, 18)
                    }
                    TranscriptRows(messages: messages, cwd: cwd)
                    if agent.active && error == nil { ActiveTranscriptLabel(title: "Working").padding(.bottom, 18) }
                    if let error { Text(error).foregroundStyle(.secondary).padding(.bottom, 18) }
                } else {
                    TranscriptPlaceholder()
                }
            }
            .backgroundPreferenceValue(TranscriptReadingAnchors.self) { anchors in
                GeometryReader { geometry in LazyStackRows(frames: anchors.values.map { geometry[$0] }) }
            }
            // The last row's own space stands in for padding below it.
            .frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 16)
        }
    }
}
