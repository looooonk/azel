import Foundation

/// Routes each runtime packet to the state it changes. TurnEvents.swift updates transcripts, and
/// RuntimeRequests.swift handles the packets that wait for an answer.
@MainActor
extension DesktopStore {
    func receive(_ event: JSONObject, from source: Harness, at receivedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
                 prepared: RuntimeItems? = nil) {
        guard let method = event["method"] as? String else { return }
        let params = event["params"] as? JSONObject ?? [:]
        if source == .codex, let thread = params["threadId"] as? String, let request = titleRequests[thread] {
            if let id = event["id"] {
                peers[source]?.reject(id, code: -32603, message: "Title requests cannot use tools.")
            } else {
                request.receive(method, params)
            }
            return
        }
        if method == RuntimePacketLimit.notification {
            let explanation = RuntimePacketLimit.explanation
            if let id = event["id"] { peers[source]?.reject(id, code: -32603, message: explanation) }
            notice = "\(source.title): \(explanation)"
            return
        }
        if let id = event["id"] {
            handleRequest(id: id, method: method, params: params, from: source)
            return
        }

        switch method {
        case "serverRequest/resolved":
            guard let id = params["requestId"] else { return }
            approvals.removeAll { $0.harness == source && $0.id == "\(source.rawValue):\(id)" }
            updateDisplay()
        case "account/rateLimits/updated":
            receiveUsage(params, from: source)
        case "account/login/completed":
            guard source == .codex, let id = params["loginId"] as? String, id == loginID else { return }
            loginID = nil
            let succeeded = params["success"] as? Bool == true
            notice = succeeded ? "Signed in to Codex." : "Codex sign-in did not complete."
            if succeeded { refresh() }
        case "thread/started":
            if let raw = params["thread"] as? JSONObject { registerThread(raw, from: source) }
        default:
            guard let threadID = params["threadId"] as? String else { return }
            receiveThreadEvent(method, params, threadID: threadID, from: source, at: receivedAt, prepared: prepared)
        }
    }

    private func receiveThreadEvent(_ method: String, _ params: JSONObject, threadID: String, from source: Harness,
                                    at receivedAt: TimeInterval, prepared: RuntimeItems?) {
        let key = "\(source.rawValue)/\(threadID)"
        switch method {
        case "thread/archived":
            markArchived(key)
        case "thread/unarchived":
            archivedAt[key] = nil
            if let peer = peers[source] { Task { try? await fetchSessions(peer, after: nil, version: refreshVersion) } }
        case "thread/goal/updated", "thread/goal/cleared":
            if source == .codex { applyGoal(ComposerGoal(params["goal"] as? JSONObject), to: key) }
        case "thread/queue/changed":
            Task {
                do { try await refreshQueue(threadID, from: source) }
                catch { notice = "Could not read the message queue: \(error.localizedDescription)" }
            }
        case "thread/name/updated":
            guard let name = params["threadName"] as? String else { return }
            threadStates[key]?.pendingTitle = nil
            for request in titleRequests.values where request.target == key { request.cancel() }
            let title = DesktopSession.firstLine(name) ?? "New chat"
            sessionReads[source]?.changes[key, default: .init()].title = title
            sessionIndex[key]?.title = title
            updateListedSession(key)
        case "thread/closed":
            closeThread(threadID, key: key, from: source)
        case "turn/started":
            startTurn(params, key: key, from: source)
        case "turn/completed":
            finishTurn(params, threadID: threadID, key: key, from: source, at: receivedAt, prepared: prepared)
        default:
            updateTurn(method, params, threadID: threadID, key: key, from: source, at: receivedAt, prepared: prepared)
        }
    }

    /// A child agent's thread only records its parent, which is where its prompts appear. It never joins the chat list.
    private func registerThread(_ raw: JSONObject, from source: Harness) {
        if let parent = raw["parentThreadId"] as? String {
            guard let child = raw["id"] as? String else { return }
            parentThreads["\(source.rawValue)/\(child)"] = parent
            updateDisplay()
            return
        }
        guard raw["ephemeral"] as? Bool != true, let session = DesktopSession(raw, harness: source),
              sessionIndex[session.id] == nil, archivedAt[session.id] == nil else { return }
        sessionReads[source]?.created(session)
        sessionIndex[session.id] = session
        rebuildSessions()
    }

    private func closeThread(_ threadID: String, key: String, from source: Harness) {
        sessionReads[source]?.changes[key, default: .init()].active = false
        if sessionIndex[key]?.active == true {
            sessionIndex[key]?.active = false
            updateListedSession(key)
        }
        let state = threadStates[key]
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
    }
}
