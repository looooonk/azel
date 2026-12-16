import Foundation

struct DesktopAgent: Identifiable, Equatable {
    let id: String
    var name = ""
    var status = "running"
    var summary = ""
    var model = ""
    var effort = ""
    var active: Bool { ["running", "pendingInit", "inProgress", "started", "interacted"].contains(status) }
    var displayName: String { name.isEmpty ? "Agent \(id.prefix(8))" : name }
}

struct ConversationActivity: Equatable {
    var agents: [String: DesktopAgent] = [:]
    var sources = ConversationSources()

    mutating func message(from item: JSONObject, cwd: String?) -> ChatMessage? {
        if item["type"] as? String == "commandExecution" {
            return ChatMessage.command(item, parsed: sources.recordCommand(item, cwd: cwd))
        }
        record(item, cwd: cwd)
        return ChatMessage.fromItem(item)
    }

    mutating func record(_ item: JSONObject, cwd: String? = nil) {
        let type = item["type"] as? String
        sources.record(item, cwd: cwd)
        if type == "subAgentActivity", let id = item["agentThreadId"] as? String {
            var agent = agents[id] ?? DesktopAgent(id: id)
            agent.name = (item["agentPath"] as? String)?.split(separator: "/").last.map(String.init) ?? agent.name
            if let kind = item["kind"] as? String, ["started", "interacted", "completed", "interrupted"].contains(kind) {
                agent.status = kind
            }
            agent.model = item["model"] as? String ?? agent.model
            agent.effort = item["reasoningEffort"] as? String ?? agent.effort
            agents[id] = agent
        }
        if type == "collabAgentToolCall" {
            let states = item["agentsStates"] as? [String: JSONObject] ?? [:]
            for id in Set(item["receiverThreadIds"] as? [String] ?? []).union(states.keys) {
                var agent = agents[id] ?? DesktopAgent(id: id)
                agent.status = states[id]?["status"] as? String ?? agent.status
                agent.summary = (states[id]?["message"] as? String) ?? (item["prompt"] as? String) ?? agent.summary
                agent.model = item["model"] as? String ?? agent.model
                agent.effort = item["reasoningEffort"] as? String ?? agent.effort
                agents[id] = agent
            }
        }
    }

    /// `agents`, with the names this activity has recorded for them.
    func named(_ agents: [DesktopAgent]) -> [DesktopAgent] {
        agents.map { original in
            var agent = original
            if let name = self.agents[agent.id]?.name, !name.isEmpty { agent.name = name }
            return agent
        }
    }
}

@MainActor
extension DesktopStore {
    func readAgent(_ agent: DesktopAgent, parent: DesktopSession) async throws -> [ChatMessage] {
        var params: JSONObject = ["threadId": agent.id, "includeTurns": true]
        if parent.harness == .claude { params["parentThreadId"] = parent.threadID }
        let peer = try await connect(parent.harness)
        let snapshot = try await peer.readThread(params)
        return try await snapshot.history(peer: peer).items
    }
}
