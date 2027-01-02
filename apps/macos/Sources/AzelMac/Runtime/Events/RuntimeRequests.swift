import Foundation

/// A server request in the terms the user decides on. Decoding one neither reads nor changes the store.
private struct RuntimeRequest {
    let title: String
    let detail: String
    /// Empty when the runtime offered no decision this app can send back.
    let choices: [String]
    /// Nil for approvals, and for a question request without a readable question.
    var form: QuestionForm?

    /// Returns nil for a method this app doesn't support.
    init?(method: String, params: JSONObject, permissions: JSONObject, source: Harness) {
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            let approval = CommandApproval(method: method, params: params, source: source)
            title = approval.title
            detail = approval.detail
            choices = approval.choices
        case "item/permissions/requestApproval":
            title = "Grant permissions for this turn?"
            var lines = Self.summary(params)
            if let data = try? JSONSerialization.data(withJSONObject: permissions, options: [.prettyPrinted, .sortedKeys]),
               let scope = String(data: data, encoding: .utf8) { lines += "\n" + scope }
            detail = lines
            choices = ["decline", "accept"]
        case "item/tool/requestUserInput":
            title = "Question from \(source.title)"
            detail = Self.summary(params)
            choices = ["decline", "submit"]
            form = QuestionForm((params["questions"] as? [JSONObject] ?? []).compactMap { AgentQuestion(request: $0, harness: source) })
        default:
            return nil
        }
    }

    private static func summary(_ params: JSONObject) -> String {
        [params["command"], params["reason"], params["cwd"]].compactMap { $0 as? String }.joined(separator: "\n\n")
    }
}

extension RuntimePeer {
    /// Ends a server request without showing a prompt. This only answers the runtime, so a caller that should also
    /// tell the user sets `notice`. A closed connection has nothing left to answer.
    func reject(_ id: Any, code: Int, message: String) {
        try? write(["id": id, "error": ["code": code, "message": message] as JSONObject])
    }
}

/// Shows the runtime's requests as prompts and sends the user's decisions back.
@MainActor
extension DesktopStore {
    func handleRequest(id: Any, method: String, params: JSONObject, from source: Harness,
                       connection: RuntimePeer? = nil, prefix: String? = nil, agent: String? = nil, review: AgentApproval? = nil) {
        let target = connection ?? peers[source]
        if let thread = params["threadId"] as? String,
           let state = threadStates["\(source.rawValue)/\(thread)"],
           !state.acceptsEvent(for: params["turnId"] as? String) {
            target?.reject(id, code: -32602, message: "The request belongs to a turn that is no longer active.")
            return
        }
        let permissions = params["permissions"] as? JSONObject ?? [:]
        guard let request = RuntimeRequest(method: method, params: params, permissions: permissions, source: source) else {
            target?.reject(id, code: -32601, message: "This desktop client does not support \(method).")
            return
        }
        let choices = request.choices
        guard !choices.isEmpty else {
            let message = "The runtime offered no supported approval options. No access was granted."
            target?.reject(id, code: -32602, message: message)
            notice = message
            return
        }
        if method == "item/tool/requestUserInput", request.form == nil {
            try? target?.write(["id": id, "result": ["answers": [:] as JSONObject]])
            return
        }
        guard let thread = params["threadId"] as? String else {
            target?.reject(id, code: -32602, message: "A conversation ID is required.")
            return
        }
        let origin = agent ?? sessionIndex["\(source.rawValue)/\(thread)"]?.title
        let prompt = ApprovalPrompt(id: (prefix ?? "\(source.rawValue):") + "\(id)", source: .server(id: id, method: method), harness: source, threadID: thread,
                                    title: request.title, detail: ([source.title, origin].compactMap { $0 }.joined(separator: " · ") + "\n\n" + request.detail),
                                    choices: choices, form: request.form, requestedPermissions: permissions,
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
