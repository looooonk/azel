import SwiftUI

struct AgentOverview: View {
    @Environment(DesktopStore.self) private var store
    let agents: [DesktopAgent]
    @Binding var showsMessages: Bool
    let select: (String) -> Void
    @State private var chosenRun: UUID?
    @State private var filter = AgentMessageLog.Filter.all
    @State private var menu = false
    @State private var latest = 0

    var body: some View {
        let runs = store.selected.map { AgentMessageRun.runs(in: store.agentHistory, parent: $0.id) } ?? []
        let run = runs.first { $0.id == chosenRun } ?? runs.last
        VStack(spacing: 0) {
            if let run {
                HStack(spacing: 4) {
                    tab("Agents", messages: false)
                    tab("Messages", messages: true)
                    Spacer(minLength: 0)
                    if showsMessages {
                        if runs.count > 1, let index = runs.firstIndex(where: { $0.id == run.id }) {
                            Text("Run \(index + 1)").font(DesktopFont.caption).foregroundStyle(.secondary)
                        }
                        SymbolButton(title: "Filter messages", symbol: "line.3.horizontal.decrease.circle",
                                     active: menu || filter != .all, side: 24) { menu.toggle() }
                            .azelPopup(isPresented: $menu, trailing: true) { options(runs, current: run.id) }
                        SymbolButton(title: "Latest message", symbol: "arrow.down.to.line", side: 24) { latest += 1 }
                    }
                }.padding(.horizontal, 10).padding(.vertical, 7)
                Divider()
            }
            if showsMessages, let run {
                AgentMessages(run: run, filter: filter, latest: latest)
                    .id(run.id)
            } else {
                AgentList(agents: agents, select: select)
            }
        }
    }

    private func tab(_ title: String, messages: Bool) -> some View {
        let active = showsMessages == messages
        return Button { showsMessages = messages } label: {
            Text(title).fontWeight(.medium).padding(.horizontal, 7).padding(.vertical, 5)
                .foregroundStyle(active ? .primary : .secondary)
        }.buttonStyle(HoverButtonStyle(active: active))
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func options(_ runs: [AgentMessageRun], current: UUID) -> some View {
        VStack(spacing: 1) {
            ForEach(AgentMessageLog.Filter.allCases, id: \.self) { item in
                SelectRow(title: item.rawValue, selected: filter == item) {
                    filter = item
                    menu = false
                }
            }
            if runs.count > 1 {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(runs.indices.reversed(), id: \.self) { index in
                            let run = runs[index]
                            let date = run.started?.formatted(date: .abbreviated, time: .shortened)
                            SelectRow(title: "Run \(index + 1)", subtitle: date ?? run.agents.first?.displayName,
                                      selected: current == run.id) {
                                chosenRun = run.id
                                menu = false
                            }
                        }
                    }
                }.frame(height: min(220, CGFloat(runs.count) * 48))
            }
        }.padding(5).frame(width: 208)
    }
}

private struct AgentMessages: View {
    @Environment(DesktopStore.self) private var store
    let run: AgentMessageRun
    let filter: AgentMessageLog.Filter
    let latest: Int
    @State private var log: AgentMessageLog?
    @State private var selected: Int?

    var body: some View {
        GeometryReader { geometry in
            if let log, log.revision.filter == filter {
                if log.rows.isEmpty {
                    Text(filter == .peers ? "No messages between subagents" : "No messages").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        AgentMessageGraph(log: log, selected: $selected, latest: latest,
                                          live: !run.record.finished, cwd: store.cwd)
                        if let selected, log.rows.indices.contains(selected) {
                            Divider()
                            detail(log, index: selected)
                                .frame(height: min(280, geometry.size.height * 0.36))
                                .id(selected)
                        }
                    }
                }
            }
        }
        .onChange(of: latest) { selected = nil }
        .task(id: run.revision(filter)) {
            if log?.revision.filter != filter { selected = nil }
            let updated = await Task.detached(priority: .userInitiated) { [run, filter] in
                AgentMessageLog(run, filter: filter)
            }.value
            guard !Task.isCancelled else { return }
            log = updated
        }
    }

    private func detail(_ log: AgentMessageLog, index: Int) -> some View {
        let row = log.rows[index]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                name(log.lanes[row.from])
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                name(log.lanes[row.to])
                Spacer(minLength: 0)
                SymbolButton(title: "Copy message", symbol: "doc.on.doc", side: 22) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.text, forType: .string)
                }
                SymbolButton(title: "Close message", symbol: "xmark", side: 22) { selected = nil }
            }
            HStack {
                Text(row.kind)
                if let date = row.date { Text(date.formatted(date: .abbreviated, time: .standard)) }
            }.font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
            ScrollView {
                TranscriptMarkdown(text: row.text, cwd: store.cwd)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func name(_ lane: AgentMessageLog.Lane) -> some View {
        Text(lane.name).font(DesktopFont.headline).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(lane.swatch.map(ProjectPalette.color) ?? PanelColor.ink)
            .azelHelp(lane.name)
    }
}
