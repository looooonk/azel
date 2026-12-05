import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case agents = "Subagents", changes = "Changes", sources = "Sources"
    var id: Self { self }
    var icon: String {
        switch self {
        case .agents: "person.2"
        case .changes: "point.3.connected.trianglepath.dotted"
        case .sources: "square.stack.3d.up"
        }
    }
}

struct InspectorButton: View {
    @EnvironmentObject private var store: DesktopStore
    @Binding var tab: InspectorTab?
    @State private var visible = false
    @State private var changes: WorkspaceChanges?

    var body: some View {
        SymbolButton(title: "Conversation details", symbol: "list.bullet.circle", active: tab != nil, side: 30) {
            visible.toggle()
        }
        .azelPopup(isPresented: $visible, trailing: true) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach([InspectorTab.changes, .agents, .sources]) { page in
                    Text(page.rawValue).font(DesktopFont.caption).foregroundStyle(.secondary).padding(.top, 6)
                    Button {
                        tab = page
                        visible = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: page.icon)
                            switch page {
                            case .changes:
                                Text(changes?.branch ?? "View changes")
                                Spacer()
                                if let changes { ChangeCount(added: changes.added, removed: changes.removed) }
                            case .agents:
                                let agents = store.activity.agents.values
                                Text(agents.isEmpty ? "View subagents" : "\(agents.filter(\.active).count) working")
                                Spacer()
                            case .sources:
                                Text(store.activity.sources.sorted().first ?? "View sources"); Spacer()
                            }
                        }.padding(6)
                    }.buttonStyle(HoverButtonStyle())
                }
            }.font(DesktopFont.font(size: 12)).padding(12).frame(width: 218)
                .task(id: store.cwd) { changes = try? await WorkspaceChanges.load(at: store.cwd, scope: .worktree) }
        }
    }
}

struct ConversationInspector: View {
    @EnvironmentObject private var store: DesktopStore
    @Binding var tab: InspectorTab?
    @State private var agentID: String?
    @State private var tabs: [InspectorTab] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(tabs) { item in
                    Button { tab = item } label: {
                        Label(item.rawValue, systemImage: item.icon).lineLimit(1)
                            .font(DesktopFont.font(size: 11)).padding(.horizontal, 8).padding(.vertical, 5)
                    }.buttonStyle(HoverButtonStyle(active: tab == item))
                }
                PopupButton(title: "Add detail tab") {
                    Image(systemName: "plus").frame(width: 24, height: 24)
                } rows: { dismiss in
                    ForEach(InspectorTab.allCases) { item in
                        SelectRow(title: item.rawValue, symbol: item.icon, selected: tab == item) { tab = item; dismiss() }
                    }
                }
                Spacer()
                SymbolButton(title: "Close details", symbol: "sidebar.right", side: 24) { tab = nil }
            }.padding(.horizontal, 8).frame(height: 40)
            Divider()
            switch tab {
            case .agents:
                if let agentID, let agent = store.activity.agents[agentID], let parent = store.selected {
                    AgentDetail(agent: agent, parent: parent) { self.agentID = nil }.id(parent.id + agentID)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            let agents = store.activity.agents.values.sorted { ($0.displayName, $0.id) < ($1.displayName, $1.id) }
                            ForEach([true, false], id: \.self) { active in
                                let group = agents.filter { $0.active == active }
                                if !group.isEmpty {
                                    Text("\(active ? "Active" : "Finished") · \(group.count)").font(DesktopFont.caption).foregroundStyle(.secondary)
                                    ForEach(group) { agent in
                                        Button { self.agentID = agent.id } label: {
                                            HStack(alignment: .top, spacing: 9) {
                                                Image(systemName: "sparkle").foregroundStyle(agent.active ? Color.purple : Color.mint)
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
                            if agents.isEmpty { Text("No subagents in this chat.").foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                }
            case .changes: ChangeBrowser(cwd: store.cwd)
            case .sources:
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(store.activity.sources.sorted(), id: \.self) { name in
                            Label(name, systemImage: name == "Web search" ? "globe" : "puzzlepiece.extension")
                        }
                        if store.activity.sources.isEmpty { Text("No sources used in this chat.").foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            case nil: EmptyView()
            }
            Spacer(minLength: 0)
        }
        .font(DesktopFont.font(size: 12))
        .background(PanelColor.canvas)
        .overlay(alignment: .leading) { Divider() }
        .onChange(of: tab, initial: true) { _, item in if let item, !tabs.contains(item) { tabs.append(item) } }
        .onChange(of: store.selected?.id) { _, _ in agentID = nil }
    }
}

private struct AgentDetail: View {
    @EnvironmentObject private var store: DesktopStore
    let agent: DesktopAgent
    let parent: DesktopSession
    let back: () -> Void
    @State private var items: [ChatMessage] = []
    @State private var error: String?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SymbolButton(title: "All subagents", symbol: "arrow.left", side: 24, action: back)
                Image(systemName: "sparkle").foregroundStyle(.purple)
                Text(agent.displayName).fontWeight(.medium); Spacer()
                Text([ModelChoice.displayName(agent.model), agent.effort].filter { !$0.isEmpty }.joined(separator: " · ")).font(DesktopFont.caption).foregroundStyle(.secondary)
            }.padding(8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !agent.summary.isEmpty { Text(agent.summary).foregroundStyle(.secondary) }
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            if !item.title.isEmpty { Text(item.title).font(DesktopFont.caption.weight(.medium)).foregroundStyle(.secondary) }
                            Text(item.text).textSelection(.enabled)
                        }
                    }
                    if let error { Text(error).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }.task(id: agent.status) {
            repeat {
                do { items = try await store.readAgent(agent, parent: parent); error = nil }
                catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                if !agent.active { break }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            } while !Task.isCancelled
        }
    }
}
