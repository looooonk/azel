import SwiftUI

struct ComposerGoalEditor: View {
    @EnvironmentObject private var store: DesktopStore
    @State private var objective = ""
    @State private var budget = ""
    @State private var error: String?
    @State private var working = false
    @State private var loading = true
    @State private var loadFailed = false
    @FocusState private var focused: Bool
    let close: () -> Void

    private var budgetIsValid: Bool {
        (budget.isEmpty && store.goal?.tokenBudget == nil) || (Int(budget) ?? 0) > 0
    }

    private var budgetPrompt: String {
        if loading { return "" }
        return store.goal?.tokenBudget == nil ? "Token budget (optional)" : "Token budget"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Goal", systemImage: "target").font(DesktopFont.headline)
                Spacer()
                if let goal = store.goal { Text(goal.statusLabel).foregroundStyle(.secondary) }
                SymbolButton(title: "Close goal", symbol: "xmark", side: 22, action: close)
            }
            Group {
                // Skeletons stand in for the saved goal until it is read; prompts would suggest an empty one.
                TextField(loading ? "" : "What should Codex keep working toward?", text: $objective, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...5).focused($focused)
                    .overlay(alignment: .leading) { if loading { Skeleton { SkeletonBar(fraction: 0.62) } } }
                    .padding(8).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 7))
                HStack {
                    TextField(budgetPrompt, text: $budget).textFieldStyle(.plain)
                        .overlay(alignment: .leading) { if loading { Skeleton { SkeletonBar(width: 112) } } }
                    if let goal = store.goal, !loading { Text("\(goal.tokensUsed.formatted()) tokens used").foregroundStyle(.secondary) }
                }.padding(.horizontal, 8)
            }.disabled(loading || loadFailed)
            if !budgetIsValid && !loading {
                Text("Enter a positive token budget.").font(DesktopFont.caption).foregroundStyle(.secondary)
            }
            if let error {
                HStack {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    if loadFailed { Button("Retry") { Task { await load() } } }
                }
            }
            HStack {
                if let goal = store.goal, !loadFailed, !loading {
                    Button("Clear goal") { apply(.clear) }
                    if goal.status == "active" { Button("Pause") { apply(.status("paused")) } }
                    else if goal.status != "complete" {
                        Button("Resume") { apply(.set(objective: objective, budget: Int(budget), resume: true)) }
                            .disabled(!budgetIsValid || objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Spacer()
                Button("Cancel", action: close)
                Button(store.goal == nil ? "Start goal" : "Save goal") { apply(.set(objective: objective, budget: Int(budget))) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading || loadFailed || objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !budgetIsValid)
            }
        }
        .disabled(working)
        .padding(12)
        .task { await load() }
    }

    private func load() async {
        loading = true
        loadFailed = false
        error = nil
        defer { loading = false }
        do {
            if let session = store.selected {
                try await store.readGoal(session, peer: store.connect(.codex))
            }
            guard !Task.isCancelled else { return }
            objective = store.goal?.objective ?? ""
            budget = store.goal?.tokenBudget.map(String.init) ?? ""
            focused = true
        } catch {
            loadFailed = true
            self.error = error.localizedDescription
        }
    }

    private func apply(_ change: GoalChange) {
        guard !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await store.changeGoal(change); close() }
            catch { self.error = error.localizedDescription }
        }
    }
}
