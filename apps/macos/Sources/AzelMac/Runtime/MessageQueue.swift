import Foundation

/// A message waiting for the running turn to end. The runtime owns the queue
/// and starts each message once the turn before it finishes.
struct QueuedMessage: Identifiable, Equatable {
    let id: String
    let text: String
    /// Media attachments and mentions, which keep their place when the text is edited.
    let attachments: [JSONObject]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && (lhs.attachments as NSArray).isEqual(to: rhs.attachments)
    }

    init?(_ raw: JSONObject) {
        guard let id = raw["id"] as? String else { return nil }
        self.init(id: id, input: raw["input"] as? [JSONObject] ?? [])
    }

    init(id: String, input: [JSONObject]) {
        self.id = id
        text = input.compactMap { $0["type"] as? String == "text" && ComposerAttachment.videoURL($0) == nil ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        attachments = input.filter { $0["type"] as? String != "text" || ComposerAttachment.videoURL($0) != nil }
    }
}

/// How a draft written during a running turn reaches the agent.
enum DraftDelivery {
    /// Into the running turn, which reads it at its next step.
    case now
    /// As the next turn, once the running one ends.
    case afterTurn
}

@MainActor
extension DesktopStore {
    nonisolated static func turnInput(_ text: String, attachments: [JSONObject]) -> [JSONObject] {
        (text.isEmpty ? [] : [["type": "text", "text": text, "text_elements": [] as [Any]]]) + attachments
    }

    /// Sends the draft while a turn runs. A turn that ends first starts the next one with the draft instead.
    func deliver(_ delivery: DraftDelivery) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard busy, !text.isEmpty || !attachments.isEmpty, !loading, !submitting else { return }
        guard validateMediaAttachments() else { return }
        // Clear synchronously. A delay here would let a later keystroke
        // extend the submitted text, or erase a second, identical draft.
        let input = takeDraft(text: text)
        if delivery == .now {
            sendCapturedDraft(input, text: text)
            return
        }
        submitting = true
        notice = nil
        let start = turnStart
        Task {
            var handedOff = false
            defer {
                if !handedOff { restoreDraft(input, text: text) }
                finishFollowUp()
                if let thread = selected, let state = threadStates[thread.id] {
                    state.draft = draft
                    state.attachments = attachments
                    state.mentions = mentions
                }
                updateDisplay()
            }
            do {
                let ready = try await input.prepared()
                await start?.value
                guard failedStartRecovery == nil,
                      let thread = selected, let state = threadStates[thread.id] else { return }
                if agentRuns[thread.id] != nil || state.queue.contains(where: \.afterAgents) {
                    let blocks = try await Task.detached { try ready.wireInput() }.value
                    state.queue.append(QueuedMessage(id: "after-agents/\(UUID())", input: blocks))
                    handedOff = true
                    if agentRuns[thread.id] == nil && state.turnID == nil { drainAgentQueue(thread, state: state) }
                    return
                }
                if state.turnID == nil {
                    // The turn finished while preparing this input. A new
                    // send now owns it, including restoring it on failure.
                    handedOff = true
                    submitting = false
                    sendCapturedDraft(ready, text: text)
                    return
                }
                let peer = try await connect(thread.harness)
                let params: JSONObject = ["threadId": thread.threadID, "clientUserMessageId": UUID().uuidString]
                let revision = state.queueRevision
                let reply = try await peer.request("thread/queue/add", params, input: ready)
                handedOff = true
                if let queued = (reply["queuedSubmission"] as? JSONObject).flatMap(QueuedMessage.init) {
                    guard !state.queue.contains(where: { $0.id == queued.id }) else { return }
                    if state.queueRevision != revision && state.queueRead == nil {
                        // An intervening listing may already have seen this
                        // entry leave the queue. Confirm before showing it.
                        try await refreshQueue(thread.threadID, from: thread.harness)
                    } else {
                        state.confirmQueueChange(since: revision)
                        state.queue.append(queued)
                    }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    func editQueued(_ message: QueuedMessage, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !message.attachments.isEmpty else { return }
        if message.afterAgents, let thread = selected, let state = threadStates[thread.id],
           let index = state.queue.firstIndex(where: { $0.id == message.id }) {
            state.queue[index] = QueuedMessage(id: message.id, input: Self.turnInput(text, attachments: message.attachments))
            updateDisplay()
            return
        }
        changeQueue("thread/queue/update", ["queuedSubmissionId": message.id,
                                            "input": Self.turnInput(text, attachments: message.attachments)]) { state, reply in
            guard let updated = (reply["queuedSubmission"] as? JSONObject).flatMap(QueuedMessage.init),
                  let index = state.queue.firstIndex(where: { $0.id == updated.id }) else { return }
            state.queue[index] = updated
        }
    }

    func cancelQueued(_ message: QueuedMessage) {
        if message.afterAgents, let thread = selected {
            threadStates[thread.id]?.queue.removeAll { $0.id == message.id }
            updateDisplay()
            return
        }
        changeQueue("thread/queue/delete", ["queuedSubmissionId": message.id]) { state, _ in
            state.queue.removeAll { $0.id == message.id }
        }
    }

    /// Starts a message left waiting after the turn before it was stopped.
    func startQueued(_ message: QueuedMessage) {
        guard let existing = selected, !busy, !loading, !sending, !submitting else { return }
        if message.afterAgents, let state = threadStates[existing.id] {
            drainAgentQueue(existing, state: state, first: message)
            return
        }
        submitting = true
        notice = nil
        let choices = composerChoices
        let directory = cwd
        let project = currentProject
        Task {
            defer { submitting = false; updateDisplay() }
            do {
                let peer = try await connect(existing.harness)
                // Codex starts queued messages only on a conversation it has loaded.
                let (thread, state) = try await prepareThread(existing, peer: peer, choices: choices, directory: directory,
                                                              project: project, title: message.text)
                let revision = state.queueRevision
                let reply = try await peer.request("thread/queue/start", ["threadId": thread.threadID,
                                                                          "queuedSubmissionId": message.id])
                state.acknowledgeStart(reply)
                state.confirmQueueChange(since: revision)
                state.queue.removeAll { $0.id == message.id }
            } catch { notice = error.localizedDescription }
        }
    }

    private func changeQueue(_ method: String, _ fields: JSONObject,
                             apply: @escaping (ThreadViewState, JSONObject) -> Void) {
        guard let thread = selected, let state = threadStates[thread.id] else { return }
        Task {
            do {
                let peer = try await connect(thread.harness)
                var params = fields
                params["threadId"] = thread.threadID
                let revision = state.queueRevision
                let reply = try await peer.request(method, params)
                state.confirmQueueChange(since: revision)
                apply(state, reply)
                updateDisplay()
            } catch { notice = error.localizedDescription }
        }
    }
}

private extension ThreadViewState {
    /// Invalidate a listing that predates the request. A listing already
    /// prompted by its change notification should be allowed to finish.
    func confirmQueueChange(since revision: Int) {
        if queueRevision == revision { queueRevision += 1 }
    }
}
