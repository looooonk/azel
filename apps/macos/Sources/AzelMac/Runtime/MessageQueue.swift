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
        let input = raw["input"] as? [JSONObject] ?? []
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

    /// Removes what was just sent from the composer, keeping anything the user added since.
    func clearSent(_ text: String, attachments sent: [ComposerAttachment], mentions sentMentions: [ComposerPlugin],
                   from state: ThreadViewState) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
        let sentIDs = Set(sent.map(\.id))
        attachments.removeAll { sentIDs.contains($0.id) }
        mentions.removeAll { sentMentions.contains($0) }
        state.draft = draft
        state.attachments = attachments
        state.mentions = mentions
    }

    /// Sends the draft while a turn runs. A turn that ends first starts the next one with the draft instead.
    func deliver(_ delivery: DraftDelivery) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard busy, !text.isEmpty || !attachments.isEmpty, !loading, !submitting else { return }
        guard validateMediaAttachments() else { return }
        if delivery == .now {
            sendDraft()
            return
        }
        submitting = true
        notice = nil
        let sentAttachments = attachments
        let sentMentions = mentions
        let input = ComposerInput(text: text, attachments: sentAttachments, mentions: sentMentions)
        Task {
            defer { submitting = false; updateDisplay() }
            // A new chat has no conversation until its first turn starts.
            let start = turnStart
            let ready: ComposerInput
            do { ready = try await input.prepared() }
            catch { notice = error.localizedDescription; return }
            await start?.value
            guard let thread = selected, let state = threadStates[thread.id] else { return }
            guard state.turnID != nil else {
                // The composer is still editable while delivery waits on
                // turn/start. Only send the input captured by the Queue key.
                submitting = false
                clearSent(text, attachments: sentAttachments, mentions: sentMentions, from: state)
                sendCapturedDraft(ready, text: text)
                return
            }
            do {
                let peer = try await connect(thread.harness)
                let params: JSONObject = ["threadId": thread.threadID, "clientUserMessageId": UUID().uuidString]
                let reply = try await peer.request("thread/queue/add", params, input: ready)
                if let queued = (reply["queuedSubmission"] as? JSONObject).flatMap(QueuedMessage.init) {
                    state.queueRevision += 1
                    if !state.queue.contains(where: { $0.id == queued.id }) { state.queue.append(queued) }
                }
                clearSent(text, attachments: sentAttachments, mentions: sentMentions, from: state)
            } catch { notice = error.localizedDescription }
        }
    }

    func refreshQueue(_ threadID: String, from source: Harness) async throws {
        let key = "\(source.rawValue)/\(threadID)"
        guard let state = threadStates[key], let peer = peers[source] else { return }
        state.queueRevision += 1
        let revision = state.queueRevision
        var queue: [QueuedMessage] = []
        var cursor: String?
        var requested = Set<String>()
        while true {
            var params: JSONObject = ["threadId": threadID, "limit": 100]
            if let cursor { params["cursor"] = cursor }
            let reply = try await peer.request("thread/queue/list", params)
            guard revision == state.queueRevision else { return }
            queue += (reply["data"] as? [JSONObject] ?? []).compactMap(QueuedMessage.init)
            guard let next = reply["nextCursor"] as? String, !next.isEmpty else { break }
            guard requested.insert(next).inserted else {
                throw DesktopError("The runtime returned a repeated message queue page.")
            }
            cursor = next
        }
        state.queue = queue
        if selected?.id == key { updateDisplay() }
    }

    func editQueued(_ message: QueuedMessage, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !message.attachments.isEmpty else { return }
        changeQueue("thread/queue/update", ["queuedSubmissionId": message.id,
                                            "input": Self.turnInput(text, attachments: message.attachments)]) { state, reply in
            guard let updated = (reply["queuedSubmission"] as? JSONObject).flatMap(QueuedMessage.init),
                  let index = state.queue.firstIndex(where: { $0.id == updated.id }) else { return }
            state.queue[index] = updated
        }
    }

    func cancelQueued(_ message: QueuedMessage) {
        changeQueue("thread/queue/delete", ["queuedSubmissionId": message.id]) { state, _ in
            state.queue.removeAll { $0.id == message.id }
        }
    }

    /// Starts a message left waiting after the turn before it was stopped.
    func startQueued(_ message: QueuedMessage) {
        guard let existing = selected, !busy, !loading, !sending, !submitting else { return }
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
                let reply = try await peer.request("thread/queue/start", ["threadId": thread.threadID,
                                                                          "queuedSubmissionId": message.id])
                state.acknowledgeStart(reply)
                state.queueRevision += 1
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
                let reply = try await peer.request(method, params)
                state.queueRevision += 1
                apply(state, reply)
                updateDisplay()
            } catch { notice = error.localizedDescription }
        }
    }
}
