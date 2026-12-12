import Foundation

@MainActor
extension DesktopStore {
    func send() {
        guard !busy, !sending, !loading, !submitting else { return }
        sendDraft()
    }

    func sendDraft() {
        guard validateMediaAttachments() else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentAttachments = attachments
        let sentMentions = mentions
        guard !text.isEmpty || !sentAttachments.isEmpty else { return }
        let input = Self.turnInput(text, attachments: sentAttachments.map(\.input) + sentMentions.map(\.input))
        draft = ""
        attachments = []
        mentions = []
        submitInput(input, title: text.isEmpty ? sentAttachments.first?.title ?? "Attachment" : text) { delivered in
            guard !delivered else { return }
            let current = self.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            self.draft = current.isEmpty ? text : [text, self.draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
            self.attachments = sentAttachments + self.attachments
            self.mentions = sentMentions + self.mentions.filter { !sentMentions.contains($0) }
        }
    }

    /// Shows the input before any runtime round trip, whether it starts or steers a turn.
    func submitInput(_ input: [JSONObject], title: String, completed: @escaping (Bool) -> Void) {
        let steering = busy
        let priorStart = turnStart
        let existing = selected
        let choices = composerChoices
        let directory = cwd
        let project = currentProject
        let clientID = UUID().uuidString
        guard let request = ChatMessage.outgoing(id: clientID, input: input) else { completed(false); return }
        var holder = existing.flatMap { threadStates[$0.id] }.flatMap { $0.resumed ? $0 : nil }
        if let holder { holder.hold(request) }
        else { outgoing.append((existing?.id, request)) }
        if steering { submitting = true }
        else {
            sending = true
            startingTurn = true
            cancelStartingTurn = false
        }
        notice = nil
        sentCount += 1
        updateDisplay()
        let task = Task {
            var delivered = false
            defer {
                outgoing.removeAll { $0.message.id == clientID }
                if !delivered { holder?.withdraw(clientID) }
                if steering { submitting = false }
                else { startingTurn = false; sending = false; cancelStartingTurn = false; turnStart = nil }
                completed(delivered)
                holder?.draft = draft
                holder?.attachments = attachments
                holder?.mentions = mentions
                updateDisplay()
            }
            do {
                await priorStart?.value
                let target = existing ?? (steering ? selected : nil)
                if steering && target == nil { throw DesktopError("The conversation could not be started.") }
                let peer = try await connect(choices.harness)
                if !steering && cancelStartingTurn { return }
                let (thread, state) = try await prepareThread(target, peer: peer, choices: choices, directory: directory,
                                                              project: project, title: title)
                if holder == nil {
                    state.hold(request)
                    holder = state
                    outgoing.removeAll { $0.message.id == clientID }
                }
                if !steering && cancelStartingTurn { return }
                let fields: JSONObject = ["threadId": thread.threadID, "input": input, "clientUserMessageId": clientID]
                if let turnID = state.turnID {
                    guard steering else { throw DesktopError("This conversation already has a running turn.") }
                    var params = fields
                    params["expectedTurnId"] = turnID
                    do {
                        _ = try await peer.request("turn/steer", params)
                        delivered = true
                        return
                    } catch {
                        guard state.turnID == nil else { throw error }
                    }
                }
                if steering {
                    // The previous turn ended during delivery. Put this request after its separator.
                    state.withdraw(clientID)
                    state.hold(request)
                }
                var params = choices.turnParameters(roots: project?.roots ?? [])
                params.merge(fields) { _, value in value }
                let reply = try await peer.request("turn/start", params)
                delivered = true
                saveSettings(choices, of: thread)
                if let id = (reply["turn"] as? JSONObject)?["id"] as? String, id != state.lastFinishedTurnID { state.turnID = id }
                if !steering && cancelStartingTurn, state.turnID != nil { stop() }
                savePendingProject(thread)
            } catch { notice = error.localizedDescription }
        }
        if !steering { turnStart = task }
    }
}
