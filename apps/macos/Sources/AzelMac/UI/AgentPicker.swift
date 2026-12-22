import SwiftUI

struct AgentPicker: View {
    @Environment(DesktopStore.self) private var store
    let close: () -> Void
    private enum Page { case harness(UUID?), model(UUID), effort(UUID) }
    @State private var page: Page?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch page {
            case .harness(let id):
                back("Choose harness")
                ForEach(Harness.allCases) { harness in
                    let available = store.catalog[harness]?.isEmpty == false
                    SelectRow(title: harness.title, harness: harness,
                              subtitle: available ? nil : store.catalogFailures.contains(harness) ? "Unavailable" : "Loading models…",
                              selected: store.agentPlan.rows.first { $0.id == id }?.harness == harness) {
                        choose(harness, replacing: id)
                    }.disabled(!available)
                }
            case .model(let id):
                back("Choose model")
                if let row = store.agentPlan.rows.first(where: { $0.id == id }) {
                    ModelList(models: store.catalog[row.harness] ?? [], selected: row.model) { model in
                        choose(row.harness, replacing: id, model: model)
                    }
                }
            case .effort(let id):
                back("Choose effort")
                if let row = store.agentPlan.rows.first(where: { $0.id == id }) {
                    ForEach(efforts(row), id: \.self) { effort in
                        SelectRow(title: effortName(effort), selected: effort == row.effort) {
                            if let i = index(id) { store.agentPlan.rows[i].effort = effort }
                            page = nil
                        }
                    }
                }
            case nil: overview
            }
        }
        .padding(9).frame(width: page == nil ? 396 : 255)
        .font(DesktopFont.callout).textSelection(.disabled)
        .onAppear { for harness in Harness.allCases { store.loadCatalogIfNeeded(harness) } }
    }

    @ViewBuilder private var overview: some View {
        HStack {
            Text("Subagents").fontWeight(.semibold)
            if store.agentPlan.count > 0 { Text("\(store.agentPlan.count)").foregroundStyle(.secondary) }
            Spacer()
            Text("Next message").font(DesktopFont.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 5).padding(.vertical, 3)
        HStack(spacing: 2) {
            ForEach(AgentPlan.Mode.allCases, id: \.self) { mode in
                let selected = store.agentPlan.mode == mode
                PopupMenuButton(selected: selected) {
                    if mode == .selected && store.agentPlan.rows.isEmpty { page = .harness(nil) }
                    else { store.agentPlan.mode = mode }
                } label: {
                    Text(mode.rawValue).frame(maxWidth: .infinity).frame(height: 25)
                        .background(selected ? PanelColor.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(HoverButtonStyle())
            }
        }.padding(2).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 8))
        if store.agentPlan.mode == .selected {
            PopupScrollView(limit: 230) {
                VStack(spacing: 4) {
                    ForEach(store.agentPlan.rows) { row in configuration(row) }
                }
            }
        } else {
            Text(store.agentPlan.mode == .disabled ? "Ask the harness to work alone. Native delegation controls vary by harness." : "Use the harness’s usual delegation settings.")
                .foregroundStyle(.secondary).padding(5).fixedSize(horizontal: false, vertical: true)
        }
        PopupMenuButton { page = .harness(nil) } label: {
            Label("Add configuration", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }.buttonStyle(HoverButtonStyle()).disabled(store.agentPlan.configuredCount >= AgentPlan.limit)
        if store.agentPlan.mode == .selected {
            Divider()
            PopupMenuButton { store.agentPlan.required.toggle() } label: {
                HStack {
                    Image(systemName: store.agentPlan.required ? "checkmark.square.fill" : "square")
                    Text("Require all selected agents")
                    Spacer()
                }.padding(5)
            }.buttonStyle(HoverButtonStyle())
            if store.agentPlan.required {
                Text("Unused slots run an independent review. Each agent uses its harness subscription.")
                    .font(DesktopFont.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 5)
            }
        }
        HStack {
            PopupMenuButton { store.agentPlan = AgentPlan() } label: { Text("Reset").padding(6) }
                .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
            Spacer()
            PopupMenuButton(action: close) { Text("Done").fontWeight(.medium).padding(.horizontal, 13).frame(height: 26) }
                .buttonStyle(HoverButtonStyle(active: true))
        }
    }

    private func configuration(_ row: AgentPlan.Row) -> some View {
        HStack(spacing: 4) {
            HStack(spacing: 1) {
                SymbolButton(title: "Decrease count", symbol: "minus", side: 20) { adjust(row, by: -1) }.disabled(row.count == 1)
                Text("\(row.count)").monospacedDigit().frame(width: 17)
                SymbolButton(title: "Increase count", symbol: "plus", side: 20) { adjust(row, by: 1) }
                    .disabled(store.agentPlan.configuredCount >= AgentPlan.limit)
            }.padding(2).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 0) {
                PopupMenuButton { page = .harness(row.id) } label: {
                    HStack(spacing: 5) {
                        BrandMark.harness(row.harness, size: 12)
                        Text(row.harness.title)
                        arrow
                    }.padding(.horizontal, 6).frame(height: 22)
                }.buttonStyle(HoverButtonStyle())
                PopupMenuButton { page = .model(row.id) } label: {
                    HStack(spacing: 5) {
                        Text(choice(row)?.name ?? "Unavailable").lineLimit(1)
                        arrow
                    }.padding(.horizontal, 6).frame(height: 22)
                }.buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            PopupMenuButton { page = .effort(row.id) } label: {
                HStack(spacing: 5) {
                    Text(row.effort.isEmpty ? "Default" : effortName(row.effort))
                    arrow
                }.padding(5)
            }.buttonStyle(HoverButtonStyle()).disabled(efforts(row).isEmpty)
            SymbolButton(title: "Remove configuration", symbol: "xmark", side: 22) {
                store.agentPlan.rows.removeAll { $0.id == row.id }
                if store.agentPlan.rows.isEmpty { store.agentPlan.mode = .automatic }
            }.foregroundStyle(.secondary)
        }.padding(.vertical, 3).padding(.horizontal, 4)
    }

    private var arrow: some View { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary) }

    private func back(_ title: String) -> some View {
        PopupMenuButton { page = nil } label: {
            Label(title, systemImage: "arrow.left").frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }.buttonStyle(HoverButtonStyle())
    }

    private func choice(_ row: AgentPlan.Row) -> ModelChoice? { store.catalog[row.harness]?.first { $0.id == row.model } }
    private func efforts(_ row: AgentPlan.Row) -> [String] { choice(row)?.efforts.filter { $0 != "ultracode" } ?? [] }
    private func index(_ id: UUID?) -> Int? { store.agentPlan.rows.firstIndex { $0.id == id } }

    private func adjust(_ row: AgentPlan.Row, by delta: Int) {
        guard let i = index(row.id), row.count + delta > 0, store.agentPlan.count + delta <= AgentPlan.limit else { return }
        store.agentPlan.rows[i].count += delta
    }

    private func choose(_ harness: Harness, replacing id: UUID?, model: String? = nil) {
        let catalog = store.catalog[harness] ?? []
        guard let selected = catalog.first(where: { $0.id == model }) ?? catalog.first(where: \.isDefault) ?? catalog.first else { return }
        var row = AgentPlan.Row(harness: harness, model: selected.id, effort: selected.defaultEffort)
        if !efforts(row).contains(row.effort) { row.effort = efforts(row).first ?? "" }
        if let i = index(id) {
            row.count = store.agentPlan.rows[i].count
            store.agentPlan.rows[i] = row
        } else {
            guard store.agentPlan.configuredCount < AgentPlan.limit else { return }
            store.agentPlan.rows.append(row)
        }
        store.agentPlan.mode = .selected
        page = nil
    }
}

struct AgentControls: View {
    let run: AgentRun
    let slot: AgentSlot
    @State private var draft = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                TextField(slot.status.active ? "Message agent" : "Follow-up task", text: $draft)
                    .textFieldStyle(.plain).onSubmit(send)
                SymbolButton(title: "Send", symbol: "arrow.up.circle", side: 24, action: send)
                if slot.status.active {
                    SymbolButton(title: "Stop agent", symbol: "stop.circle", side: 24) { run.interrupt(slot.id) }
                }
            }
            if let error { Text(error).font(DesktopFont.caption).foregroundStyle(.secondary) }
        }.padding(8)
    }

    private func send() {
        let text = draft
        guard !text.isEmpty else { return }
        Task {
            do {
                if slot.status.active {
                    _ = try await run.perform("azel_send_message", sender: "parent", args: ["to": slot.id, "message": text])
                } else {
                    _ = try await run.perform("azel_followup", sender: "parent", args: ["slot": slot.id, "task": text])
                }
                if draft == text { draft = "" }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}
