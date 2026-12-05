import Foundation

extension ChatMessage {
    static func fromItem(_ raw: JSONObject) -> ChatMessage? {
        guard let id = raw["id"] as? String, let type = raw["type"] as? String else { return nil }
        let role: MessageRole
        let title: String
        let text: String
        switch type {
        case "userMessage":
            role = .user; title = "You"
            text = (raw["content"] as? [JSONObject] ?? []).compactMap {
                ($0["text"] as? String) ?? ($0["path"] as? String) ?? ($0["name"] as? String)
            }.joined(separator: "\n")
        case "agentMessage":
            role = .assistant; title = "Azel"; text = raw["text"] as? String ?? ""
        case "reasoning":
            role = .reasoning; title = "Thinking"
            let summary = raw["summary"] as? [String] ?? []
            text = (summary.isEmpty ? raw["content"] as? [String] ?? [] : summary).joined(separator: "\n")
        case "commandExecution":
            role = .tool; title = raw["command"] as? String ?? "Command"
            text = raw["aggregatedOutput"] as? String ?? ""
        case "fileChange":
            role = .tool; title = "File changes"
            text = (raw["changes"] as? [JSONObject] ?? []).map {
                [$0["path"], $0["diff"]].compactMap { $0 as? String }.joined(separator: "\n")
            }.joined(separator: "\n\n")
        case "subAgentActivity", "collabAgentToolCall":
            role = .tool; title = "Agent activity"
            text = [raw["agentPath"], raw["kind"], raw["tool"], raw["prompt"]].compactMap { $0 as? String }.joined(separator: " · ")
        case "plan":
            role = .assistant; title = "Plan"; text = raw["text"] as? String ?? ""
        case "mcpToolCall", "dynamicToolCall":
            role = .tool; title = [raw["server"], raw["namespace"], raw["tool"]].compactMap { $0 as? String }.joined(separator: " · ")
            let result = raw["result"] as? JSONObject
            let content = result?["content"] as? [JSONObject] ?? raw["contentItems"] as? [JSONObject] ?? []
            text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        default:
            role = .tool
            title = type.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).capitalized
            text = (raw["query"] ?? raw["text"] ?? raw["status"]) as? String ?? ""
        }
        return ChatMessage(id: id, role: role, text: text, title: title)
    }
}

@MainActor
extension DesktopStore {
    func receive(_ event: JSONObject, from source: Harness) {
        guard let method = event["method"] as? String else { return }
        let params = event["params"] as? JSONObject ?? [:]
        if let id = event["id"] {
            handleRequest(id: id, method: method, params: params, from: source)
            return
        }
        if method == "serverRequest/resolved", let id = params["requestId"] {
            approvals.removeAll { $0.harness == source && $0.id == "\(source.rawValue):\(id)" }
            updateDisplay()
            return
        }
        if method == "account/login/completed" {
            guard source == .codex, let id = params["loginId"] as? String, id == loginID else { return }
            loginID = nil
            notice = params["success"] as? Bool == true ? "Signed in to Codex." : "Codex sign-in did not complete."
            if params["success"] as? Bool == true { refresh() }
            return
        }
        if method == "thread/started", let raw = params["thread"] as? JSONObject, raw["ephemeral"] as? Bool != true,
           raw["parentThreadId"] as? String == nil, let session = DesktopSession(raw, harness: source), sessionIndex[session.id] == nil {
            sessionIndex[session.id] = session
            rebuildSessions()
            return
        }
        guard let threadID = params["threadId"] as? String else { return }
        let key = "\(source.rawValue)/\(threadID)"
        if method == "thread/name/updated", let name = params["threadName"] as? String {
            sessionIndex[key]?.title = name
            rebuildSessions()
            return
        }
        guard let state = threadStates[key] else { return }
        let turn = params["turn"] as? JSONObject ?? [:]
        switch method {
        case "thread/closed":
            state.turnID = nil
            state.resumed = false
        case "turn/started":
            state.turnID = turn["id"] as? String
            sessionIndex[key]?.updatedAt = Date()
            rebuildSessions()
        case "turn/completed":
            state.lastFinishedTurnID = turn["id"] as? String
            if state.turnID == state.lastFinishedTurnID { state.turnID = nil }
            for raw in turn["items"] as? [JSONObject] ?? [] {
                state.activity.record(raw)
                if let item = ChatMessage.fromItem(raw) { state.put(item) }
            }
            if let error = turn["error"] as? JSONObject, let msg = error["message"] as? String {
                state.put(ChatMessage(id: "\(turn["id"] ?? "")-error", role: .system, text: msg, title: "Turn failed"))
            }
        case "item/started", "item/completed":
            if let raw = params["item"] as? JSONObject {
                state.activity.record(raw)
                if let item = ChatMessage.fromItem(raw) { state.put(item) }
            }
        case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta",
             "item/reasoning/summaryTextDelta", "item/plan/delta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
            if let index = state.items.lastIndex(where: { $0.id == id }) {
                state.items[index].text.append(delta)
            } else {
                let role: MessageRole = method.contains("reasoning") ? .reasoning : method.contains("outputDelta") ? .tool : .assistant
                state.put(ChatMessage(id: id, role: role, text: delta, title: role == .assistant ? "Azel" : role == .tool ? "Output" : "Thinking"))
            }
            if key == selected?.id { scheduleRender() }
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

    private func scheduleRender() {
        guard renderTask == nil else { return }
        renderTask = Task {
            try? await Task.sleep(nanoseconds: 32_000_000)
            renderTask = nil
            updateDisplay()
        }
    }

    func handleRequest(id: Any, method: String, params: JSONObject, from source: Harness) {
        let choices: [String]
        let title: String
        var detail = [params["command"], params["reason"], params["cwd"]].compactMap { $0 as? String }.joined(separator: "\n\n")
        var questions: [ApprovalQuestion] = []
        let permissions = params["permissions"] as? JSONObject ?? [:]
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            title = method.hasPrefix("item/fileChange") ? "Allow file changes?" : "Allow this command?"
            let available = (params["availableDecisions"] as? [Any])?.compactMap { $0 as? String }
            choices = ["decline", "accept", "cancel"].filter { available?.contains($0) ?? ($0 != "cancel") }
        case "item/permissions/requestApproval":
            title = "Grant permissions for this turn?"
            if let data = try? JSONSerialization.data(withJSONObject: permissions, options: [.prettyPrinted, .sortedKeys]),
               let scope = String(data: data, encoding: .utf8) { detail += "\n" + scope }
            choices = ["decline", "accept"]
        case "item/tool/requestUserInput":
            title = "Input requested"
            questions = (params["questions"] as? [JSONObject] ?? []).compactMap { q in
                guard let id = q["id"] as? String, let question = q["question"] as? String else { return nil }
                return ApprovalQuestion(id: id, header: q["header"] as? String ?? "", question: question,
                                        options: (q["options"] as? [JSONObject] ?? []).compactMap { $0["label"] as? String },
                                        isSecret: q["isSecret"] as? Bool ?? false)
            }
            choices = ["decline", "submit"]
        default:
            try? peers[source]?.write(["id": id, "error": ["code": -32601, "message": "This desktop client does not support \(method)."] as JSONObject])
            return
        }
        let thread = params["threadId"] as? String
        let origin = thread.flatMap { sessionIndex["\(source.rawValue)/\($0)"]?.title }
        let prompt = ApprovalPrompt(id: "\(source.rawValue):\(id)", method: method, wireID: id, harness: source, threadID: thread,
                                    title: title, detail: ([source.title, origin].compactMap { $0 }.joined(separator: " · ") + "\n\n" + detail),
                                    choices: choices, questions: questions, requestedPermissions: permissions)
        approvals.append(prompt)
        updateDisplay()
    }

    func answer(_ promptID: String, choice: String, answers: [String: String] = [:]) {
        guard let prompt = approval, prompt.id == promptID, prompt.choices.contains(choice), let peer = peers[prompt.harness] else { return }
        var packet: JSONObject = ["id": prompt.wireID]
        switch prompt.method {
        case "item/tool/requestUserInput":
            if choice == "submit" {
                let values = answers.mapValues { ["answers": [$0]] }
                packet["result"] = ["answers": values]
            } else {
                packet["error"] = ["code": -32000, "message": "The user declined to answer."] as JSONObject
            }
        case "item/permissions/requestApproval":
            packet["result"] = ["permissions": choice == "accept" ? prompt.requestedPermissions : [:], "scope": "turn"] as JSONObject
        default:
            packet["result"] = ["decision": choice]
        }
        do { try peer.write(packet) }
        catch { notice = error.localizedDescription }
        approvals.removeAll { $0.id == prompt.id }
        updateDisplay()
    }
}
