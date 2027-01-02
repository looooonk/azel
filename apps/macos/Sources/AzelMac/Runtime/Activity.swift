import Foundation

struct DesktopAgent: Identifiable, Equatable {
    let id: String
    var agentHarness: Harness?
    var agentThread: String?
    var previousThreads: [String] = []
    var slotID: String?
    var assignments: [AgentAssignment] = []
    // A native tool call can appear both while streaming and in a history replay.
    var nativeTaskIDs: Set<String> = []
    var taskCount: Int { slotID == nil ? nativeTaskIDs.count : assignments.count }
    var reuses: Int { max(0, taskCount - 1) }
    var name = ""
    var status = "running"
    var summary = ""
    var model = ""
    var effort = ""
    var active: Bool { ["reserved", "running", "pendingInit", "inProgress", "started", "interacted"].contains(status) }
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
            let receivers = Set(item["receiverThreadIds"] as? [String] ?? [])
            for id in receivers.union(states.keys) {
                var agent = agents[id] ?? DesktopAgent(id: id)
                if receivers.contains(id), item["status"] as? String == "completed",
                   let tool = item["tool"] as? String, tool == "spawnAgent" || tool == "followupTask",
                   let call = item["id"] as? String {
                    agent.nativeTaskIDs.insert(call)
                }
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
        if let harness = agent.agentHarness {
            var messages: [ChatMessage] = []
            for thread in agent.previousThreads + [agent.agentThread].compactMap({ $0 }) {
                try Task.checkCancellation()
                do {
                    let peer: RuntimePeer
                    if thread == agent.agentThread, let live = agentRuns[parent.id]?.peer(for: agent.id) {
                        peer = live
                    } else { peer = try await connect(harness) }
                    let snapshot = try await peer.readThread(["threadId": thread, "includeTurns": true])
                    var items = try await snapshot.history(peer: peer).items
                    // Positional message IDs can recur after a fresh start.
                    if !agent.previousThreads.isEmpty {
                        for index in items.indices { items[index].id = "\(thread)/\(items[index].id)" }
                    }
                    messages.append(contentsOf: items)
                } catch {
                    // A missing earlier thread must not hide its replacement.
                    if thread == agent.agentThread { throw error }
                }
            }
            return messages
        }
        var params: JSONObject = ["threadId": agent.id, "includeTurns": true]
        if parent.harness == .claude { params["parentThreadId"] = parent.threadID }
        let peer = try await connect(parent.harness)
        let snapshot = try await peer.readThread(params)
        return try await snapshot.history(peer: peer).items
    }
}
