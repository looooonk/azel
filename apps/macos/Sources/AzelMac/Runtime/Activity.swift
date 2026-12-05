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

struct ConversationActivity {
    var agents: [String: DesktopAgent] = [:]
    var sources = Set<String>()

    mutating func record(_ item: JSONObject) {
        let type = item["type"] as? String
        if type == "mcpToolCall", let server = item["server"] as? String { sources.insert(server) }
        if type == "webSearch" { sources.insert("Web search") }
        if type == "subAgentActivity", let id = item["agentThreadId"] as? String {
            var agent = agents[id] ?? DesktopAgent(id: id)
            agent.name = (item["agentPath"] as? String)?.split(separator: "/").last.map(String.init) ?? agent.name
            if let kind = item["kind"] as? String {
                if kind == "completed" || kind == "interrupted" { agent.status = kind }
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
}

@MainActor
extension DesktopStore {
    var activity: ConversationActivity {
        selected.flatMap { threadStates[$0.id]?.activity } ?? ConversationActivity()
    }

    func readAgent(_ agent: DesktopAgent, parent: DesktopSession) async throws -> [ChatMessage] {
        var params: JSONObject = ["threadId": agent.id, "includeTurns": true]
        if parent.harness == .claude { params["parentThreadId"] = parent.threadID }
        let peer = try await connect(parent.harness)
        let reply = try await peer.request("thread/read", params)
        guard let thread = reply["thread"] as? JSONObject else { throw DesktopError("The agent history is unavailable.") }
        let state = ThreadViewState()
        state.applyHistory(thread)
        return state.items
    }
}
