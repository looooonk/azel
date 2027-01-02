import Foundation

@MainActor
extension DesktopStore {
    /// Mirrors the open chat's state into the store. `ThreadViewState` is not observable, so views read these copies.
    func updateDisplay() {
        let state = selected.flatMap { threadStates[$0.id] }
        renderTask?.cancel()
        renderTask = nil
        let openQuestions = Set(approvals.compactMap { prompt -> String? in
            guard case let .assistant(id) = prompt.source, prompt.threadID == selected?.threadID,
                  prompt.harness == selected?.harness else { return nil }
            return id
        })
        displayTranscript(state, hiding: openQuestions)
        var visibleActivity = state?.activity ?? ConversationActivity()
        if let selected { addAgents(to: &visibleActivity, for: selected.id) }
        activity = visibleActivity
        activeLabel = state?.activeLabel ?? "Working"
        liveOutputRate = state?.outputRate?.live
        liveTurnStarted = state?.liveTurnStarted
        let run = selected.flatMap { agentRuns[$0.id] }
        busy = startingTurn || state?.turnID != nil || run != nil || state?.drainingAgents == true
        if let run, state?.turnID == nil { activeLabel = run.awaitingTitle ? "Naming chat" : "Waiting for subagents" }
        queue = state?.queue ?? []
        let prompt = selected.flatMap { pendingPrompt(for: $0) }
        // A review can pass to the user without changing the provider's ID.
        if prompt?.id != approval?.id || prompt?.review?.id != approval?.review?.id { approval = prompt }
    }
}
