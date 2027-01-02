import Foundation

@MainActor
extension DesktopStore {
    func receive(_ event: JSONObject, from source: Harness, at receivedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
                 prepared: RuntimeItems? = nil) {
        guard let method = event["method"] as? String else { return }
        let params = event["params"] as? JSONObject ?? [:]
        if source == .codex, let thread = params["threadId"] as? String, let request = titleRequests[thread] {
            if let id = event["id"] {
                try? peers[source]?.write(["id": id, "error": ["code": -32603, "message": "Title requests cannot use tools."] as JSONObject])
            } else {
                request.receive(method, params)
            }
            return
        }
        if method == RuntimePacketLimit.notification {
            let explanation = RuntimePacketLimit.explanation
            if let id = event["id"] {
                try? peers[source]?.write(["id": id, "error": ["code": -32603, "message": explanation] as JSONObject])
            }
            notice = "\(source.title): \(explanation)"
            return
        }
        if let id = event["id"] {
            handleRequest(id: id, method: method, params: params, from: source)
            return
        }
        if method == "serverRequest/resolved", let id = params["requestId"] {
            approvals.removeAll { $0.harness == source && $0.id == "\(source.rawValue):\(id)" }
            updateDisplay()
            return
        }
        if method == "account/rateLimits/updated" {
            receiveUsage(params, from: source)
            return
        }
        if method == "account/login/completed" {
            guard source == .codex, let id = params["loginId"] as? String, id == loginID else { return }
            loginID = nil
            notice = params["success"] as? Bool == true ? "Signed in to Codex." : "Codex sign-in did not complete."
            if params["success"] as? Bool == true { refresh() }
            return
        }
        if method == "thread/started", let raw = params["thread"] as? JSONObject,
           let child = raw["id"] as? String, let parent = raw["parentThreadId"] as? String {
            parentThreads["\(source.rawValue)/\(child)"] = parent
            updateDisplay()
            return
        }
        if method == "thread/started", let raw = params["thread"] as? JSONObject, raw["ephemeral"] as? Bool != true,
           raw["parentThreadId"] as? String == nil, let session = DesktopSession(raw, harness: source),
           sessionIndex[session.id] == nil, archivedAt[session.id] == nil {
            sessionReads[source]?.created(session)
            sessionIndex[session.id] = session
            rebuildSessions()
            return
        }
        guard let threadID = params["threadId"] as? String else { return }
        let key = "\(source.rawValue)/\(threadID)"
        if method == "thread/archived" {
            markArchived(key)
            return
        }
        if method == "thread/unarchived" {
            archivedAt[key] = nil
            if let peer = peers[source] { Task { try? await fetchSessions(peer, after: nil, version: refreshVersion) } }
            return
        }
        if source == .codex, method == "thread/goal/updated" || method == "thread/goal/cleared" {
            applyGoal(ComposerGoal(params["goal"] as? JSONObject), to: key)
            return
        }
        if method == "thread/queue/changed" {
            Task {
                do { try await refreshQueue(threadID, from: source) }
                catch { notice = "Could not read the message queue: \(error.localizedDescription)" }
            }
            return
        }
        if method == "thread/name/updated", let name = params["threadName"] as? String {
            threadStates[key]?.pendingTitle = nil
            for request in titleRequests.values where request.target == key { request.cancel() }
            let title = DesktopSession.firstLine(name) ?? "New chat"
            sessionReads[source]?.changes[key, default: .init()].title = title
            sessionIndex[key]?.title = title
            updateListedSession(key)
            return
        }
        let turn = params["turn"] as? JSONObject ?? [:]
        let state = threadStates[key]
        if method == "thread/closed" {
            sessionReads[source]?.changes[key, default: .init()].active = false
            if sessionIndex[key]?.active == true {
                sessionIndex[key]?.active = false
                updateListedSession(key)
            }
            state?.disconnect()
            if key != selected?.id { state?.unloadHistory() }
            // Synchronous requests cannot be answered after this subscription
            // closes. An asynchronous question can still be answered later.
            let count = approvals.count
            approvals.removeAll { prompt in
                guard case .server = prompt.source else { return false }
                return prompt.harness == source && prompt.threadID == threadID
            }
            if selected?.id == key || count != approvals.count { updateDisplay() }
            return
        }
        if method == "turn/started" || method == "turn/completed" {
            guard let id = turn["id"] as? String else { return }
            let starting = method == "turn/started"
            if let state {
                if starting {
                    // A bridged provider can reuse positional IDs on a new
                    // subscription. Codex turn IDs identify a single turn.
                    if source == .codex, state.hasFinished(id) { return }
                    if state.turnID == id, state.outputRate?.witnessedStart == true { return }
                } else if !state.acceptsEvent(for: id) { return }
            }
            let now = Date()
            if let read = sessionReads[source] {
                read.changes[key, default: .init()].active = starting
                if starting { read.changes[key, default: .init()].updatedAt = now }
            }
            if sessionIndex[key] != nil {
                sessionIndex[key]?.active = starting
                if starting { sessionIndex[key]?.updatedAt = now }
                else if key != selected?.id { unread.insert(key) }
                updateListedSession(key)
            }
        }
        guard let state else { return }
        if method.hasPrefix("item/") || method == "thread/tokenUsage/updated" || method == "error",
           !state.acceptsEvent(for: params["turnId"] as? String) { return }
        if let id = params["turnId"] as? String, id == state.turnID {
            if state.outputRate == nil {
                state.outputRate = TurnOutputRate(id: id, harness: source, witnessedStart: false)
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
            if total > (previous ?? 0), let id = params["turnId"] as? String, id == state.turnID,
               let last = (usage["last"] as? JSONObject)?["outputTokens"] as? Int, last > 0 {
                state.outputRate?.codexReport(last, at: receivedAt)
                if key == selected?.id { liveOutputRate = state.outputRate?.live }
            }
            return
        case "turn/started":
            guard let id = turn["id"] as? String else { return }
            state.turnID = id
            if state.outputRate?.witnessedStart != true {
                state.outputRate = TurnOutputRate(id: id, harness: source, witnessedStart: true)
            }
            state.liveTurnStarted = (turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? Date()
            state.activeLabel = "Working"
        case "turn/modelActivity":
            guard let id = params["turnId"] as? String, id == state.turnID else { return }
            switch (params["activity"] as? JSONObject)?["type"] as? String {
            case "toolInput": state.activeLabel = "Preparing a tool call"
            case "waitingForTool": state.activeLabel = "Waiting for tool results"
            case "generating": state.activeLabel = "Working"
            default: return
            }
            if key == selected?.id { activeLabel = state.activeLabel }
            return
        case "turn/completed":
            guard let id = turn["id"] as? String else { return }
            state.recordFinish(id)
            let isCurrent = state.turnID == id
            applyItems(prepared, method: method, params: params, thread: threadID, state: state, source: source)
            state.finishPendingTools(status: turn["status"] as? String == "completed" ? "finished" : "interrupted")
            let speed = isCurrent ? state.outputRate?.summary(at: receivedAt, durationMs: turn["durationMs"] as? Int) : nil
            let record = turnSpeedHistory.finish(turn, id: id, speed: speed, state: state, chat: key)
            for message in ChatMessage.turnEnding(turn, observedStart: isCurrent ? state.liveTurnStarted : nil,
                                                  speed: record?.speed, savedDuration: record?.durationMs) { state.put(message) }
            if isCurrent {
                state.turnID = nil
                state.liveTurnStarted = nil
            }
        case "item/started", "item/completed":
            applyItems(prepared, method: method, params: params, thread: threadID, state: state, source: source)
        case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta",
             "item/plan/delta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
            if let index = state.items.lastIndex(where: { $0.id == id }) {
                state.appendDelta(delta, at: index)
            } else {
                let role: MessageRole = method.contains("outputDelta") ? .tool : .assistant
                state.put(ChatMessage(id: id, role: role, text: delta, title: role == .assistant ? "Azel" : "Output",
                                      toolStatus: role == .tool ? "inProgress" : nil))
            }
            if key == selected?.id {
                // Give short replies a faster cadence. Keep batching long
                // Markdown and tool output at their existing rate.
                let shortReply = state.items.last.map {
                    $0.id == id && $0.role == .assistant && $0.text.utf8.count <= TranscriptSegments.minimumLength
                } ?? false
                scheduleRender(interval: .milliseconds(shortReply ? 24 : 32))
            }
            return
        case "error":
            if params["willRetry"] as? Bool != true, let error = params["error"] as? JSONObject, let msg = error["message"] as? String {
                state.put(ChatMessage(id: "\(params["turnId"] ?? "")-error", role: .system, text: msg, title: "Runtime error"))
            }
        default: return
        }
        if key == selected?.id { updateDisplay() }
        else if method == "turn/completed", let thread = sessionIndex[key] { releaseIfIdle(thread) }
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

    func handleRequest(id: Any, method: String, params: JSONObject, from source: Harness,
                       connection: RuntimePeer? = nil, prefix: String? = nil, agent: String? = nil, review: AgentApproval? = nil) {
        let target = connection ?? peers[source]
        if let thread = params["threadId"] as? String,
           let state = threadStates["\(source.rawValue)/\(thread)"],
           !state.acceptsEvent(for: params["turnId"] as? String) {
            let error: JSONObject = ["code": -32602, "message": "The request belongs to a turn that is no longer active."]
            try? target?.write(["id": id, "error": error])
            return
        }
        let choices: [String]
        let title: String
        var detail = [params["command"], params["reason"], params["cwd"]].compactMap { $0 as? String }.joined(separator: "\n\n")
        var form: QuestionForm?
        let permissions = params["permissions"] as? JSONObject ?? [:]
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            let request = CommandApproval(method: method, params: params, source: source)
            title = request.title
            detail = request.detail
            choices = request.choices
            guard !choices.isEmpty else {
                let message = "The runtime offered no supported approval options. No access was granted."
                try? target?.write(["id": id, "error": ["code": -32602, "message": message] as JSONObject])
                notice = message
                return
            }
        case "item/permissions/requestApproval":
            title = "Grant permissions for this turn?"
            if let data = try? JSONSerialization.data(withJSONObject: permissions, options: [.prettyPrinted, .sortedKeys]),
               let scope = String(data: data, encoding: .utf8) { detail += "\n" + scope }
            choices = ["decline", "accept"]
        case "item/tool/requestUserInput":
            title = "Question from \(source.title)"
            form = QuestionForm((params["questions"] as? [JSONObject] ?? []).compactMap { AgentQuestion(request: $0, harness: source) })
            guard form != nil else {
                try? target?.write(["id": id, "result": ["answers": [:] as JSONObject]])
                return
            }
            choices = ["decline", "submit"]
        default:
            try? target?.write(["id": id, "error": ["code": -32601, "message": "This desktop client does not support \(method)."] as JSONObject])
            return
        }
        guard let thread = params["threadId"] as? String else {
            try? target?.write(["id": id, "error": ["code": -32602, "message": "A conversation ID is required."] as JSONObject])
            return
        }
        let origin = agent ?? sessionIndex["\(source.rawValue)/\(thread)"]?.title
        let prompt = ApprovalPrompt(id: (prefix ?? "\(source.rawValue):") + "\(id)", source: .server(id: id, method: method), harness: source, threadID: thread,
                                    title: title, detail: ([source.title, origin].compactMap { $0 }.joined(separator: " · ") + "\n\n" + detail),
                                    choices: choices, form: form, requestedPermissions: permissions,
                                    review: choices.contains("accept") && choices.contains("decline") ? review : nil)
        approvals.append(prompt)
        updateDisplay()
    }

    func answer(_ promptID: String, choice: String) {
        guard let prompt = approval, prompt.id == promptID, prompt.choices.contains(choice) else { return }
        if choice == "submit", let form = prompt.form, form.questions.contains(where: { form.answers(for: $0).isEmpty }) { return }
        switch prompt.source {
        case let .assistant(itemID):
            if choice == "submit" {
                guard !submitting, !sending, !loading, selected?.threadID == prompt.threadID, let form = prompt.form else { return }
                do {
                    let input = try form.reply(to: itemID)
                    submitInput(ComposerInput(blocks: input), title: form.current.title) { delivered in
                        if delivered { self.approvals.removeAll { $0.id == prompt.id } }
                    }
                } catch { notice = error.localizedDescription }
                return
            }
        case .server:
            guard let peer = approvalPeer(for: prompt) else { return }
            do { try sendApproval(prompt, choice: choice, to: peer) }
            catch { notice = error.localizedDescription; return }
        }
        approvals.removeAll { $0.id == prompt.id }
        refreshApproval(prompt)
    }

    func takeOver(_ prompt: ApprovalPrompt) {
        guard let review = prompt.review, let index = approvals.firstIndex(where: { $0.review?.id == review.id }) else { return }
        approvals[index].review = nil
        refreshApproval(prompt)
    }

    private func refreshApproval(_ prompt: ApprovalPrompt) {
        let parts = prompt.id.split(separator: "/", maxSplits: 2)
        if parts.count == 3, let run = agentRuns.values.first(where: { $0.record.id.uuidString == parts[0] }) {
            run.updateDecision(for: String(parts[1]))
        }
        updateDisplay()
    }

    func sendApproval(_ prompt: ApprovalPrompt, choice: String, to peer: RuntimePeer) throws {
        guard case let .server(id, method) = prompt.source, prompt.choices.contains(choice) else {
            throw DesktopError("This decision is unavailable for the pending request.")
        }
        var packet: JSONObject = ["id": id]
        switch method {
        case "item/tool/requestUserInput":
            var values: [String: [String: [String]]] = [:]
            if choice == "submit", let form = prompt.form {
                for question in form.questions { values[question.id] = ["answers": form.answers(for: question)] }
            }
            packet["result"] = ["answers": values]
        case "item/permissions/requestApproval":
            packet["result"] = ["permissions": choice == "accept" ? prompt.requestedPermissions : [:], "scope": "turn"] as JSONObject
        default:
            packet["result"] = ["decision": choice]
        }
        try peer.write(packet)
    }
}
