import Foundation

/// Applies a turn's notifications to the chat list and, once a chat has been opened, to its transcript.
@MainActor
extension DesktopStore {
    func startTurn(_ params: JSONObject, key: String, from source: Harness) {
        guard let turn = params["turn"] as? JSONObject, let id = turn["id"] as? String else { return }
        let state = threadStates[key]
        if let state {
            // A bridged provider can reuse positional IDs on a new
            // subscription. Codex turn IDs identify a single turn.
            if source == .codex, state.hasFinished(id) { return }
            if state.turnID == id, state.outputRate?.witnessedStart == true { return }
        }
        let now = Date()
        if let read = sessionReads[source] {
            read.changes[key, default: .init()].active = true
            read.changes[key, default: .init()].updatedAt = now
        }
        if sessionIndex[key] != nil {
            sessionIndex[key]?.active = true
            sessionIndex[key]?.updatedAt = now
            updateListedSession(key)
        }

        guard let state else { return }
        state.turnID = id
        if state.outputRate?.witnessedStart != true {
            state.outputRate = TurnOutputRate(id: id, harness: source, witnessedStart: true)
        }
        state.liveTurnStarted = (turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? Date()
        state.activeLabel = "Working"
        if key == selected?.id { updateDisplay() }
    }

    func finishTurn(_ params: JSONObject, threadID: String, key: String, from source: Harness, at receivedAt: TimeInterval,
                    prepared: RuntimeItems?) {
        guard let turn = params["turn"] as? JSONObject, let id = turn["id"] as? String else { return }
        let state = threadStates[key]
        if let state, !state.acceptsEvent(for: id) { return }
        sessionReads[source]?.changes[key, default: .init()].active = false
        if sessionIndex[key] != nil {
            sessionIndex[key]?.active = false
            if key != selected?.id { unread.insert(key) }
            updateListedSession(key)
        }

        guard let state else { return }
        state.recordFinish(id)
        let isCurrent = state.turnID == id
        applyItems(prepared, method: "turn/completed", params: params, thread: threadID, state: state, source: source)
        state.finishPendingTools(status: turn["status"] as? String == "completed" ? "finished" : "interrupted")
        let speed = isCurrent ? state.outputRate?.summary(at: receivedAt, durationMs: turn["durationMs"] as? Int) : nil
        let record = turnSpeedHistory.finish(turn, id: id, speed: speed, state: state, chat: key)
        for message in ChatMessage.turnEnding(turn, observedStart: isCurrent ? state.liveTurnStarted : nil,
                                              speed: record?.speed, savedDuration: record?.durationMs) { state.put(message) }
        if isCurrent {
            state.turnID = nil
            state.liveTurnStarted = nil
        }
        if key == selected?.id { updateDisplay() }
        else if let session = sessionIndex[key] { releaseIfIdle(session) }
    }

    /// Applies the item, usage, activity and error notifications between a turn's start and its completion.
    /// Reasoning deltas only count toward the output rate, and unknown notifications show nothing.
    func updateTurn(_ method: String, _ params: JSONObject, threadID: String, key: String, from source: Harness,
                    at receivedAt: TimeInterval, prepared: RuntimeItems?) {
        let turnID = params["turnId"] as? String
        guard let state = threadStates[key], state.acceptsEvent(for: turnID) else { return }
        let isCurrent = turnID != nil && turnID == state.turnID
        if let turnID, isCurrent {
            if state.outputRate == nil {
                state.outputRate = TurnOutputRate(id: turnID, harness: source, witnessedStart: false)
            }
            state.outputRate?.record(method, params, at: receivedAt)
            if key == selected?.id, liveOutputRate != state.outputRate?.live { liveOutputRate = state.outputRate?.live }
        }

        switch method {
        case "thread/tokenUsage/updated":
            guard source == .codex, let usage = params["tokenUsage"] as? JSONObject,
                  let total = (usage["total"] as? JSONObject)?["outputTokens"] as? Int else { return }
            let previous = state.lastTotalOutput
            state.lastTotalOutput = total
            if isCurrent, total > (previous ?? 0),
               let last = (usage["last"] as? JSONObject)?["outputTokens"] as? Int, last > 0 {
                state.outputRate?.codexReport(last, at: receivedAt)
                if key == selected?.id { liveOutputRate = state.outputRate?.live }
            }
        case "turn/modelActivity":
            guard isCurrent else { return }
            switch (params["activity"] as? JSONObject)?["type"] as? String {
            case "toolInput": state.activeLabel = "Preparing a tool call"
            case "waitingForTool": state.activeLabel = "Waiting for tool results"
            case "generating": state.activeLabel = "Working"
            default: return
            }
            if key == selected?.id { activeLabel = state.activeLabel }
        case "item/started", "item/completed":
            applyItems(prepared, method: method, params: params, thread: threadID, state: state, source: source)
            if key == selected?.id { updateDisplay() }
        case "item/agentMessage/delta", "item/plan/delta":
            appendDelta(params, role: .assistant, to: state, key: key)
        case "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            appendDelta(params, role: .tool, to: state, key: key)
        case "error":
            if params["willRetry"] as? Bool != true, let error = params["error"] as? JSONObject, let msg = error["message"] as? String {
                state.put(ChatMessage(id: "\(params["turnId"] ?? "")-error", role: .system, text: msg, title: "Runtime error"))
            }
            if key == selected?.id { updateDisplay() }
        default: return
        }
    }

    /// - Parameter role: The role of the message to add if the item's start never arrived.
    private func appendDelta(_ params: JSONObject, role: MessageRole, to state: ThreadViewState, key: String) {
        guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
        if let index = state.items.lastIndex(where: { $0.id == id }) {
            state.appendDelta(delta, at: index)
        } else {
            state.put(ChatMessage(id: id, role: role, text: delta, title: role == .assistant ? "Azel" : "Output",
                                  toolStatus: role == .tool ? "inProgress" : nil))
        }
        guard key == selected?.id else { return }
        // Give short replies a faster cadence. Keep batching long
        // Markdown and tool output at their existing rate.
        let shortReply = state.items.last.map {
            $0.id == id && $0.role == .assistant && $0.text.utf8.count <= TranscriptSegments.minimumLength
        } ?? false
        scheduleRender(interval: .milliseconds(shortReply ? 24 : 32))
    }

    private func scheduleRender(interval: Duration) {
        guard renderTask == nil else { return }
        // Publish the first packet in this main-actor turn. Otherwise even
        // an idle chat can miss the next display pass waiting for a Task.
        let now = ContinuousClock.now
        guard let last = lastStreamRender, last + interval > now else {
            lastStreamRender = now
            updateDisplay()
            return
        }

        renderTask = Task {
            do { try await Task.sleep(until: last + interval, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            renderTask = nil
            lastStreamRender = .now
            updateDisplay()
        }
    }
}
