import Foundation

@MainActor
extension DesktopStore {
    /// The sidebar and the composer should point to the same request, including a child agent's.
    func pendingPrompt(for session: DesktopSession) -> ApprovalPrompt? {
        // A child waiting on its parent should never hide a question for the user.
        var pendingReview: ApprovalPrompt?
        for prompt in approvals {
            guard belongs(prompt, to: session) else { continue }
            if prompt.review == nil { return prompt }
            if pendingReview == nil { pendingReview = prompt }
        }
        return pendingReview
    }

    private func belongs(_ prompt: ApprovalPrompt, to session: DesktopSession) -> Bool {
        if let run = agentRuns[session.id], prompt.id.hasPrefix(run.record.id.uuidString + "/") { return true }
        guard session.harness == prompt.harness else { return false }
        var id = prompt.threadID
        var visited = Set<String>()
        while visited.insert(id).inserted {
            if session.threadID == id || threadStates[session.id]?.activity.agents[id] != nil { return true }
            guard let parent = parentThreads["\(prompt.harness.rawValue)/\(id)"] else { break }
            id = parent
        }
        return false
    }
}
