import SwiftUI

struct ComposerGoalEditor: View {
    @Environment(DesktopStore.self) private var store
    @State private var objective = ""
    @State private var budget = ""
    @State private var hadBudget = false
    @State private var error: String?
    @State private var working = false
    @State private var loading = true
    @State private var loadFailed = false
    @FocusState private var focused: Bool
    let close: () -> Void

    private var budgetIsValid: Bool {
        budget.isEmpty || (Int(budget) ?? 0) > 0
    }

    private var budgetPrompt: String {
        if loading { return "" }
        return "Token budget (optional)"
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
            if !loading && !loadFailed {
                if !budgetIsValid {
                    Text("Enter a positive token budget.").font(DesktopFont.caption).foregroundStyle(.secondary)
                } else if hadBudget && budget.isEmpty {
                    Text("Saving or resuming removes the token limit.")
                        .font(DesktopFont.caption).foregroundStyle(.orange)
                }
            }
            if let error {
                HStack {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    if loadFailed { Button("Retry") { Task { await load() } } }
                }
            }
            if let goal = store.goal, !loadFailed, !loading {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        goalActions(goal)
                        Spacer()
                        saveActions
                    }
                    VStack(spacing: 9) {
                        HStack { goalActions(goal); Spacer() }
                        HStack { Spacer(); saveActions }
                    }
                }
            } else {
                HStack { Spacer(); saveActions }
            }
        }
        .disabled(working)
        .padding(12)
        .task { await load() }
    }

    private var canSave: Bool {
        !loading && !loadFailed && budgetIsValid && !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save(resuming: Bool = false) {
        guard canSave else { return }
        apply(.set(objective: objective, budget: Int(budget), resume: resuming, removeBudget: hadBudget && budget.isEmpty))
    }

    private func goalActions(_ goal: ComposerGoal) -> some View {
        HStack {
            Button("Clear goal") { apply(.clear) }
            if goal.status == "active" { Button("Pause") { apply(.status("paused")) } }
            else if goal.status != "complete" {
                Button("Resume") { save(resuming: true) }.disabled(!canSave)
            }
        }.fixedSize()
    }

    private var saveActions: some View {
        HStack {
            Button("Cancel", action: close)
            Button(store.goal == nil ? "Start goal" : "Save goal") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }.fixedSize()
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
            hadBudget = !budget.isEmpty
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
        let generation = store.selectionVersion
        Task {
            defer { working = false }
            guard generation == store.selectionVersion else { return }
            do { try await store.changeGoal(change); close() }
            catch { self.error = error.localizedDescription }
        }
    }
}
