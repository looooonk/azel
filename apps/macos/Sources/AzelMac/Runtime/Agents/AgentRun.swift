import Foundation

/// One composition owns its runtime connections. No global settings are changed,
/// and neither resumed chats nor unrelated windows inherit an agent endpoint.
@MainActor
final class AgentRun {
    weak var store: DesktopStore?
    let choices: ComposerChoices
    let directory: String
    let roots: [String]
    let original: String
    let required: Bool
    var record: AgentRecord
    var parent: DesktopSession?
    var hub: RuntimePeer?
    var endpoints: [String: String] = [:]
    var peers: [String: RuntimePeer] = [:]
    var turns: [String: String] = [:]
    var stopping: [String: Task<Void, Never>] = [:]
    var partial: [String: String] = [:]
    var waiting: [String: UUID] = [:]
    var reminders = 0
    var continuing = false
    var closed = false
    /// The work is done, but closing would end the process that is still naming a new chat.
    var awaitingTitle = false
    var progress: [String: AgentProgress] = [:]
    var alerts: [String: String] = [:]
    var sendingAlerts = false
    var progressMonitor: Task<Void, Never>?
    var reviewSlots = Set<String>()

    init(store: DesktopStore, plan: AgentPlan, choices: ComposerChoices, directory: String,
         roots: [String], original: String) throws {
        self.store = store
        self.choices = choices
        self.directory = directory
        self.roots = roots
        self.original = String(original.prefix(2400))
        required = plan.required
        record = AgentRecord(slots: try plan.resolve(store.catalog, parent: choices))
    }

    func prepare(existing: DesktopSession?) async throws -> RuntimePeer {
        guard let store else { throw CancellationError() }
        if let existing, let state = store.threadStates[existing.id] {
            guard state.queue.isEmpty, state.goal?.status != "active" else {
                throw DesktopError("Finish the active goal and queued messages before changing delegation.")
            }
            // Claude Code saves a copied chat on its first turn. No other process can open it before then.
            guard state.unsentForkSource == nil else {
                throw DesktopError("A copied chat can use them from its second message.")
            }
            let deadline = ContinuousClock.now + .seconds(32)
            while state.generatingTitle && ContinuousClock.now < deadline {
                guard !closed, !store.cancelStartingTurn else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(100))
            }
            for _ in 0..<10 {
                store.releaseIfIdle(existing)
                await state.release?.value
                if !state.resumed { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !state.resumed else { throw DesktopError("The conversation is still in use. Try again when it’s idle.") }
        }
        if !record.slots.isEmpty {
            let broker = RuntimePeer(harness: .claude, executable: RuntimePeer.helpers.appendingPathComponent("azel-desktop-server"),
                                     arguments: ["agent-hub"])
            hub = broker
            broker.onMessage = { [weak self] packet, _ in
                // Never block a reader on another message, especially a wait.
                Task { await self?.call(packet) }
            }
            broker.onExit = { [weak self] reason in self?.abort(reason) }
            try broker.launch()
            let reply = try await broker.request("agents/open", ["count": record.slots.count])
            guard let paths = reply as? [String: String], paths.count == record.slots.count + 1 else {
                throw DesktopError("Could not open the agent channels.")
            }
            endpoints = paths
        }
        return try await connect("parent", choices.harness)
    }

    func connect(_ role: String, _ harness: Harness) async throws -> RuntimePeer {
        guard !closed else { throw CancellationError() }
        if let peer = peers[role], !peer.closed { return peer }
        let peer = RuntimePeer.bundled(harness, agentEndpoint: endpoints[role] ?? "")
        peers[role] = peer
        peer.onMessage = { [weak self, weak peer] packet, time in
            guard let self, let peer, !self.closed, self.peers[role] === peer else { return }
            await self.receive(packet, role: role, peer: peer, time: time)
        }
        peer.onExit = { [weak self, weak peer] reason in
            guard let self, let peer, !self.closed, self.peers[role] === peer else { return }
            if role == "parent" { self.abort(reason) }
            else { self.finish(role, status: .failed, result: reason) }
        }
        try peer.launch()
        _ = try await peer.request("initialize", [
            "clientInfo": ["name":"azel_desktop","title":"Azel","version":"1"],
            "capabilities": ["experimentalApi":true]
        ])
        try peer.write(["method":"initialized"])
        return peer
    }

    func attach(_ thread: DesktopSession) {
        parent = thread
        record.parent = thread.id
        store?.agentRuns[thread.id] = self
        publish()
    }

    func peer(for key: String) -> RuntimePeer? {
        if record.parent == key { return peers["parent"] }
        for slot in record.slots {
            if record.key(slot) == key { return peers[slot.id] }
            if let thread = slot.thread, "\(slot.harness.rawValue)/\(thread)" == key { return peers[slot.id] }
        }
        return nil
    }

    func publish() {
        guard let store, let parent, !record.slots.isEmpty else { return }
        store.agentHistory.save(record) { [weak store] in store?.notice = $0 }
        if store.selected?.id == parent.id { store.updateDisplay() }
    }

    func receive(_ event: JSONObject, role: String, peer: RuntimePeer, time: TimeInterval) async {
        guard let store, let method = event["method"] as? String else { return }
        let params = event["params"] as? JSONObject ?? [:]
        let turn = params["turn"] as? JSONObject ?? [:]
        let thread = params["threadId"] as? String
        let id = turn["id"] as? String
        if event["id"] != nil || method == "serverRequest/resolved" {
            store.receiveAgentRequest(event, role: role, run: self, peer: peer)
            updateDecision(for: role)
            return
        }
        if role == "parent" {
            await store.receiveFromRuntime(event, peer: peer, at: time)
            guard let parent, thread == parent.threadID, !closed else { return }
        } else {
            guard let slot = record.slots.first(where: { $0.id == role }), slot.status.active, thread == slot.thread else { return }
            let notified = progress[role]?.notified == true
            progress[role]?.observe(method, params)
            if notified, progress[role]?.notified == false, progress[role]?.decision == nil { alerts[role] = nil }
            if method == "item/completed", let item = params["item"] as? JSONObject,
               item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                partial[role] = String(text.prefix(3000))
            }
            if method == "error", params["willRetry"] as? Bool != true,
               let error = params["error"] as? JSONObject, let message = error["message"] as? String {
                partial[role] = String(message.prefix(1000))
            }
        }
        if method == "turn/started", let id {
            turns[role] = id
            if role != "parent", let i = record.slots.firstIndex(where: { $0.id == role }) {
                record.slots[i].status = .running
                publish()
            }
        }
        if method == "thread/closed" {
            if role == "parent" { abort("The parent conversation closed.") }
            else { finish(role, status: .failed, result: "The agent conversation closed.") }
        }
        guard method == "turn/completed", let id, turns[role] == id else { return }
        turns[role] = nil
        let status = AgentSlot.Status(rawValue: turn["status"] as? String ?? "") ?? .failed
        if role == "parent" {
            continuing = false
            if status == .completed { advance() } else { cancel() }
        } else {
            let error = (turn["error"] as? JSONObject)?["message"] as? String
            finish(role, status: status, result: error ?? partial[role] ?? "No final report.")
        }
    }

    func abort(_ reason: String) {
        guard !closed else { return }
        store?.notice = reason
        cancel()
    }

    func close() {
        guard !closed else { return }
        closed = true
        progressMonitor?.cancel()
        for i in record.slots.indices {
            if record.slots[i].status.active { record.slots[i].finish(.interrupted) }
            if record.slots[i].status == .reserved { record.slots[i].status = .unused }
        }
        record.finished = true
        if let store, let parent, store.agentRuns[parent.id] === self {
            store.agentRuns[parent.id] = nil
            store.threadStates[parent.id]?.disconnect()
            if store.selected?.id != parent.id { store.threadStates[parent.id]?.unloadHistory() }
            store.sessionIndex[parent.id]?.active = false
            store.updateListedSession(parent.id)
            store.approvals.removeAll { $0.id.hasPrefix(record.id.uuidString + "/") }
            publish()
            store.updateDisplay()
        }
        hub?.shutdown()
        for peer in peers.values { peer.shutdown() }
        peers.removeAll()
    }
}
