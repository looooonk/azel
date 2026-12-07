import Foundation

/// A message waiting for the running turn to end. The runtime owns the queue
/// and starts each message once the turn before it finishes.
struct QueuedMessage: Identifiable, Equatable {
    let id: String
    let text: String
    /// Images and mentions, which keep their place when the text is edited.
    let attachments: [JSONObject]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text && (lhs.attachments as NSArray).isEqual(to: rhs.attachments)
    }

    init?(_ raw: JSONObject) {
        guard let id = raw["id"] as? String else { return nil }
        let input = raw["input"] as? [JSONObject] ?? []
        self.id = id
        text = input.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        attachments = input.filter { $0["type"] as? String != "text" }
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
    static func turnInput(_ text: String, attachments: [JSONObject]) -> [JSONObject] {
        (text.isEmpty ? [] : [["type": "text", "text": text, "text_elements": [] as [Any]]]) + attachments
    }

    /// Removes what was just sent from the composer, keeping anything the user added since.
    func clearSent(_ text: String, images sent: [ComposerImage], mentions sentMentions: [ComposerPlugin],
                   from state: ThreadViewState) {
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
        let sentIDs = Set(sent.map(\.id))
        images.removeAll { sentIDs.contains($0.id) }
        mentions.removeAll { sentMentions.contains($0) }
        state.draft = draft
        state.images = images
        state.mentions = mentions
    }

    /// Sends the draft while a turn runs. A turn that ends first starts the next one with the draft instead.
    func deliver(_ delivery: DraftDelivery) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard busy, !text.isEmpty || !images.isEmpty, !loading, !submitting else { return }
        submitting = true
        notice = nil
        let sentImages = images
        let attachments = mentions
        let input = Self.turnInput(text, attachments: sentImages.map(\.input) + attachments.map(\.input))
        Task {
            defer { submitting = false; updateDisplay() }
            // A new chat has no conversation until its first turn starts.
            await turnStart?.value
            guard let thread = selected, let state = threadStates[thread.id] else { return }
            guard let turnID = state.turnID else {
                submitting = false
                send()
                return
            }
            do {
                let peer = try await connect(thread.harness)
                var params: JSONObject = ["threadId": thread.threadID, "input": input,
                                          "clientUserMessageId": UUID().uuidString]
                switch delivery {
                case .now:
                    params["expectedTurnId"] = turnID
                    do { _ = try await peer.request("turn/steer", params) }
                    catch {
                        // The turn finished before the runtime read the message, so start the next one with it.
                        guard state.turnID == nil else { throw error }
                        submitting = false
                        send()
                        return
                    }
                case .afterTurn:
                    let reply = try await peer.request("thread/queue/add", params)
                    if let queued = (reply["queuedSubmission"] as? JSONObject).flatMap(QueuedMessage.init) {
                        state.queueRevision += 1
                        if !state.queue.contains(where: { $0.id == queued.id }) { state.queue.append(queued) }
                    }
                }
                clearSent(text, images: sentImages, mentions: attachments, from: state)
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
        repeat {
            var params: JSONObject = ["threadId": threadID, "limit": 100]
            if let cursor { params["cursor"] = cursor }
            let reply = try await peer.request("thread/queue/list", params)
            queue += (reply["data"] as? [JSONObject] ?? []).compactMap(QueuedMessage.init)
            cursor = reply["nextCursor"] as? String
        } while cursor != nil
        guard revision == state.queueRevision else { return }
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
                if let id = (reply["turn"] as? JSONObject)?["id"] as? String, id != state.lastFinishedTurnID { state.turnID = id }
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
