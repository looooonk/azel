import SwiftUI

/// Edits the subagents of the next message, or the ones every message starts with.
struct AgentPicker: View {
    enum Scope: String { case message = "Next message", defaults = "Every message" }

    @Environment(DesktopStore.self) private var store
    @Binding var plan: AgentPlan
    let scope: Scope
    private enum Page { case overview, options, edit(AgentPlan.Row) }
    @State private var page = Page.overview
    private var full: Bool { plan.count >= AgentPlan.listenerCapacity }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch page {
            case .overview: overview
            case .options: options
            case .edit(let row): editor(row)
            }
        }
        .padding(6).frame(width: 308)
        .font(DesktopFont.callout).textSelection(.disabled)
        .onAppear { for harness in Harness.allCases { store.loadCatalogIfNeeded(harness) } }
    }

    private func models(_ harness: Harness) -> [ModelChoice] {
        (store.catalog[harness] ?? []).filter { !$0.orchestrates }
    }

    /// The next agent to add for a harness: the model and effort last chosen while it still offers them, otherwise
    /// the ones it recommends.
    private func candidate(_ harness: Harness, chosen: AgentPlan.Row? = nil) -> AgentPlan.Row? {
        let models = models(harness)
        guard let model = models.first(where: { $0.id == chosen?.model }) ?? models.first(where: \.isDefault) ?? models.first
        else { return nil }
        return AgentPlan.Row(id: chosen?.id ?? UUID(), harness: harness, model: model.id,
                             effort: model.agentEffort(preferred: chosen?.effort), count: 0)
    }

    @ViewBuilder private var overview: some View {
        HStack {
            Text(scope.rawValue).foregroundStyle(.secondary).padding(.leading, 8)
            Spacer()
            PopupMenuButton { page = .options } label: {
                HStack(spacing: 5) {
                    Text(plan.policy)
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }.padding(.horizontal, 8).frame(height: 25)
            }.buttonStyle(HoverButtonStyle())
                .accessibilityLabel("Subagent use, \(plan.policy)")
                .azelHelp("Choose how to use subagents")
        }
        Divider().padding(.horizontal, 6)
        PopupScrollView(limit: 256) {
            VStack(spacing: 1) {
                ForEach(Harness.allCases) { harness in
                    let rows = plan.rows.filter { $0.harness == harness }
                    if rows.contains(where: { $0.count > 0 }) {
                        ForEach(rows) { row in agentRow(harness, row: row) }
                    } else {
                        agentRow(harness, row: candidate(harness, chosen: rows.first))
                    }
                }
            }
        }
    }

    private func agentRow(_ harness: Harness, row: AgentPlan.Row?) -> some View {
        let models = models(harness)
        let model = models.first { $0.id == row?.model }
        let count = row?.count ?? 0
        let loading = store.catalog[harness] == nil && !store.catalogFailures.contains(harness)
        let effort = row?.effort ?? ""
        let subtitle = model.map { effort.isEmpty ? $0.name : "\($0.name) · \(effortName(effort))" }
            ?? (loading ? "Loading models…" : "Unavailable")
        let canEdit = !models.isEmpty
        return HStack(spacing: 3) {
            PopupMenuButton {
                if let row { page = .edit(row) }
            } label: {
                HStack(spacing: 9) {
                    BrandMark.harness(harness, size: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(harness.title).fontWeight(.medium)
                            if canEdit {
                                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary)
                            }
                        }
                        Text(subtitle).font(DesktopFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.padding(.leading, 8).frame(height: 44)
            }.buttonStyle(HoverButtonStyle())
                .disabled(!canEdit)
                .opacity(canEdit ? 1 : 0.55)
                .azelHelp("Choose model and effort for \(harness.title)")
            HStack(spacing: 0) {
                if let row, count > 0 {
                    countButton("minus", label: count == 1 ? "Remove" : "Decrease", harness: harness) {
                        adjust(row, by: -1)
                    }
                    Text("\(count)").monospacedDigit().frame(width: 19)
                }
                countButton("plus", label: "Add", harness: harness) {
                    if let row { adjust(row, by: 1) }
                }.disabled(model == nil || full)
                    .opacity(model == nil || full ? 0.35 : 1)
            }
            .background(count == 0 ? .clear : PanelColor.strip, in: RoundedRectangle(cornerRadius: 7))
            .padding(.trailing, 4)
        }
    }

    private func countButton(_ symbol: String, label: String, harness: Harness, action: @escaping () -> Void) -> some View {
        PopupMenuButton(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).frame(width: 26, height: 26)
        }.buttonStyle(HoverButtonStyle()).accessibilityLabel("\(label) \(harness.title) subagent")
    }

    @ViewBuilder private var options: some View {
        back(scope.rawValue)
        if plan.count > 0 {
            SelectRow(title: "Use all", subtitle: "Unassigned agents review the request.", selected: plan.required) {
                plan.required = true
                page = .overview
            }
            SelectRow(title: "As needed", subtitle: "The parent chooses how many to use.", selected: !plan.required) {
                plan.required = false
                page = .overview
            }
            Divider()
        }
        SelectRow(title: "Automatic", subtitle: plan.count > 0 ? "Clear selection and use harness defaults." : "Use harness defaults.",
                  selected: plan.mode == .automatic) {
            save(plan.cleared())
            page = .overview
        }
        SelectRow(title: "Off", subtitle: "Ask the harness to work alone.", selected: plan.mode == .disabled) {
            save(plan.cleared(.disabled))
            page = .overview
        }
    }

    @ViewBuilder private func editor(_ row: AgentPlan.Row) -> some View {
        let models = models(row.harness)
        let choice = models.first { $0.id == row.model }
        let existing = plan.rows.contains { $0.id == row.id && $0.count > 0 }
        HStack {
            back(row.harness.title)
            Spacer()
            if !existing {
                PopupMenuButton {
                    adjust(row, by: 1)
                    page = .overview
                } label: { Text("Add").fontWeight(.medium).padding(.horizontal, 12).frame(height: 25) }
                    .buttonStyle(HoverButtonStyle(active: true)).disabled(choice == nil || full)
            }
        }
        Divider()
        ModelList(models: models, selected: row.model, heightLimit: 210) { id in
            guard let model = models.first(where: { $0.id == id }) else { return }
            var updated = row
            updated.model = id
            updated.effort = model.agentEffort(preferred: row.effort)
            edit(updated)
        }.fixedSize(horizontal: false, vertical: true)
        if let choice, !choice.agentEfforts.isEmpty {
            Divider()
            HStack {
                Text("Effort").foregroundStyle(.secondary)
                Spacer()
                Text(effortName(row.effort)).modifier(EffortColor(effort: row.effort))
            }.padding(.horizontal, 9).padding(.top, 4)
            EffortSlider(values: choice.agentEfforts, selection: Binding(get: { row.effort }, set: { effort in
                var updated = row
                updated.effort = effort
                edit(updated)
            })).padding(.horizontal, 8).padding(.vertical, 5)
        }
        if existing {
            Divider()
            SelectRow(title: "Add another model", symbol: "plus") {
                page = .edit(AgentPlan.Row(harness: row.harness, model: row.model, effort: row.effort, count: 0))
            }.disabled(full || models.isEmpty)
        }
    }

    private func back(_ title: String) -> some View {
        PopupMenuButton { page = .overview } label: {
            Label(title, systemImage: "chevron.left").fontWeight(.medium).padding(7)
        }.buttonStyle(HoverButtonStyle())
    }

    private func edit(_ row: AgentPlan.Row) {
        var next = plan
        if let i = next.rows.firstIndex(where: { $0.id == row.id }) { next.rows[i] = row }
        // Another model for a harness that has agents waits for Add. A harness without any keeps the choice.
        else if !next.rows.contains(where: { $0.harness == row.harness }) { next.rows.append(row) }
        save(next)
        page = .edit(row)
    }

    /// Leaves out an unused row that matches the harness's recommendation, so the row follows later ones.
    private func save(_ next: AgentPlan) {
        var next = next
        next.rows.removeAll { row in
            guard row.count == 0, let standard = candidate(row.harness) else { return false }
            return row.model == standard.model && row.effort == standard.effort
        }
        plan = next
    }

    private func adjust(_ row: AgentPlan.Row, by delta: Int) {
        guard delta < 0 || !full else { return }
        var next = plan, row = row
        row.count += delta
        if let i = next.rows.firstIndex(where: { $0.id == row.id }) { next.rows[i] = row }
        else { next.rows.append(row) }
        // A harness keeps its last row, and with it the model and effort, when that row's agents are removed.
        if row.count == 0, next.rows.contains(where: { $0.harness == row.harness && $0.id != row.id }) {
            next.rows.removeAll { $0.id == row.id }
        }
        if next.configuredCount == 0 {
            next = next.cleared()
        } else if plan.count == 0 {
            next.mode = .selected
            // A default reaches every message, however small, so its agents start out optional.
            next.required = scope == .message
        }
        save(next)
    }
}

private extension ModelChoice {
    var agentEfforts: [String] { efforts.filter { $0 != "ultracode" } }

    func agentEffort(preferred: String? = nil) -> String {
        let choices = agentEfforts
        if let preferred, choices.contains(preferred) { return preferred }
        return choices.contains(defaultEffort) ? defaultEffort : choices.first ?? ""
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
