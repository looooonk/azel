import Foundation

@MainActor
extension DesktopStore {
    /// Changes can arrive while a queue (including inline images) is still
    /// being read. Finish at most one read at a time and publish only a
    /// snapshot that includes all the changes announced so far.
    func refreshQueue(_ threadID: String, from source: Harness) async throws {
        let key = "\(source.rawValue)/\(threadID)"
        guard let state = threadStates[key], peers[source] != nil else { return }
        state.queueRevision += 1
        if let pending = state.queueRead { return try await pending.value }

        let task = Task {
            defer { state.queueRead = nil }
            while let peer = peers[source], threadStates[key] === state {
                let revision = state.queueRevision
                do {
                    let messages = try await readQueue(threadID, peer: peer) { state.queueRevision == revision }
                    guard state.queueRevision == revision, peers[source] === peer, threadStates[key] === state else {
                        continue
                    }
                    state.queue = state.queue.filter(\.afterAgents) + messages
                    if selected?.id == key { updateDisplay() }
                    return
                } catch where state.queueRevision != revision {
                    continue
                }
            }
        }
        state.queueRead = task
        try await task.value
    }

    private func readQueue(_ threadID: String, peer: RuntimePeer, current: () -> Bool) async throws -> [QueuedMessage] {
        var messages: [QueuedMessage] = []
        var positions: [String: Int] = [:]
        var cursor: String?
        var requested = Set<String>()
        var limit = 100
        while current() {
            var params: JSONObject = ["threadId": threadID, "limit": limit]
            if let cursor { params["cursor"] = cursor }
            let reply: JSONObject
            do { reply = try await peer.request("thread/queue/list", params) }
            catch is RuntimePacketLimit where limit > 1 {
                // Several queued images can exceed the pipe's packet limit.
                // Retry this cursor one message at a time.
                limit = 1
                continue
            }
            guard current() else { break }
            for item in reply["data"] as? [JSONObject] ?? [] {
                guard let message = QueuedMessage(item) else { continue }
                if let position = positions[message.id] {
                    messages[position] = message
                } else {
                    positions[message.id] = messages.count
                    messages.append(message)
                }
            }
            guard let next = reply["nextCursor"] as? String, !next.isEmpty else { break }
            guard requested.insert(next).inserted else {
                throw DesktopError("The runtime returned a repeated message queue page.")
            }
            cursor = next
        }
        return messages
    }
}
