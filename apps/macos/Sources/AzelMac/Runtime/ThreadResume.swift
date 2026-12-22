import Foundation

extension RuntimePeer {
    func resume(_ threadID: String, parameters: JSONObject, state: ThreadViewState) async throws {
        // Writer teardown happens asynchronously after unsubscribe or EOF.
        // Only retry rejection before turn admission, never a submitted prompt.
        let deadline = ContinuousClock.now + .seconds(4)
        while true {
            do {
                try await resumeOwnedThread(threadID, parameters: parameters, state: state)
                return
            } catch let error as DesktopError where harness == .codex &&
                    error.message == "thread \(threadID) already has an active writer" && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func resumeOwnedThread(_ threadID: String, parameters: JSONObject, state: ThreadViewState) async throws {
        if !state.usesHistoryPages {
            do {
                _ = try await request("thread/resume", parameters) { reply in
                    if let raw = reply["thread"] as? JSONObject {
                        let history = await ThreadHistory.read(raw, speeds: state.speeds)
                        guard !self.closed else { return }
                        state.apply(history, subscribed: true)
                    }
                    state.resumed = !self.closed
                }
                guard !closed else { throw DesktopError("The runtime disconnected during resume.") }
                return
            } catch is RuntimePacketLimit where harness == .codex {
                // The chat grew since the read. Resume succeeded on the server,
                // so detach before reading a fresh snapshot without ownership.
                state.usesHistoryPages = true
                _ = try await request("thread/unsubscribe", ["threadId": threadID])
            }
        }

        // A history too large to read in one reply also won't fit in a normal
        // resume. Confirm the latest turn against the displayed snapshot, and
        // refresh once if another writer has changed it in the meantime.
        if try await resumeIfCurrent(threadID, parameters: parameters, state: state) { return }
        let snapshot = try await readThread(["threadId": threadID], pages: true)
        let history = try await snapshot.history(peer: self, speeds: state.speeds)
        state.apply(history)
        guard try await resumeIfCurrent(threadID, parameters: parameters, state: state) else {
            throw DesktopError("The conversation changed while it was loading. Reopen it before sending.")
        }
    }

    private func resumeIfCurrent(_ threadID: String, parameters: JSONObject, state: ThreadViewState) async throws -> Bool {
        var start = parameters
        start["excludeTurns"] = true
        start["initialTurnsPage"] = ["limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"] as JSONObject
        var running = false
        _ = try await request("thread/resume", start) { reply in
            guard let page = reply["initialTurnsPage"] as? JSONObject, let turns = page["data"] as? [JSONObject] else { return }
            if turns.isEmpty {
                state.resumed = state.items.isEmpty
            } else if let latest = turns.first, let id = latest["id"] as? String {
                running = latest["status"] as? String == "inProgress"
                state.resumed = !running && state.items.last?.role == .separator && state.items.last?.id == "\(id)-separator"
            }
        }
        if state.resumed { return true }
        _ = try await request("thread/unsubscribe", ["threadId": threadID])
        if running { throw DesktopError("This conversation already has a running turn.") }
        return false
    }
}
