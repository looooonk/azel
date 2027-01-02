import Foundation

@MainActor
extension DesktopStore {
    func approvalPeer(for prompt: ApprovalPrompt) -> RuntimePeer? {
        if prompt.id.hasPrefix("\(prompt.harness.rawValue):") { return peers[prompt.harness] }
        let parts = prompt.id.split(separator: "/", maxSplits: 2)
        guard parts.count == 3,
              let run = agentRuns.values.first(where: { $0.record.id.uuidString == parts[0] }) else { return nil }
        return run.peers[String(parts[1])]
    }

    /// Separate processes may reuse the same numeric request ID.
    func receiveAgentRequest(_ event: JSONObject, role: String, run: AgentRun, peer: RuntimePeer) {
        guard let method = event["method"] as? String, let params = event["params"] as? JSONObject else { return }
        let prefix = "\(run.record.id)/\(role)/"
        if method == "serverRequest/resolved", let id = params["requestId"] {
            approvals.removeAll { $0.id == prefix + "\(id)" }
            updateDisplay()
        } else if let id = event["id"] {
            handleRequest(id: id, method: method, params: params, from: peer.harness, connection: peer,
                          prefix: prefix, agent: role == "parent" ? nil : role,
                          review: run.review(for: role, peer: peer, method: method, params: params))
        }
    }

    /// Reads the model lists a plan is checked against. Only the picker loads them otherwise, and defaults skip it.
    func loadAgentCatalogs(_ plan: AgentPlan) async throws {
        for harness in Set(plan.rows.lazy.filter { $0.count > 0 }.map(\.harness)) where catalog[harness] == nil {
            let peer = try await connect(harness)
            if catalog[harness] == nil { try await fetchModels(peer, version: refreshVersion) }
        }
    }

    func prepareRun(_ run: AgentRun, existing: DesktopSession?) async throws -> RuntimePeer {
        preparingAgents = run
        defer { preparingAgents = nil }
        let peer = try await run.prepare(existing: existing)
        guard !cancelStartingTurn else { throw CancellationError() }
        return peer
    }

    func addAgents(to activity: inout ConversationActivity, for key: String) {
        guard let groups = agentHistory.agentsByParent[key] else { return }
        for agents in groups.values {
            for agent in agents { activity.agents[agent.id] = agent }
        }
    }
}
