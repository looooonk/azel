import Foundation

@MainActor
extension DesktopStore {
    func send() {
        guard !busy, !sending, !loading, !submitting else { return }
        guard validateMediaAttachments() else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        sendCapturedDraft(takeDraft(text: text), text: text)
    }

    func takeDraft(text: String) -> ComposerInput {
        let input = ComposerInput(text: text, attachments: attachments, mentions: mentions)
        draft = ""
        attachments = []
        mentions = []
        return input
    }

    func restoreDraft(_ input: ComposerInput, text: String) {
        let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = current.isEmpty ? text : [text, draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = input.attachments + attachments
        var plugins = Set(input.mentions.map(\.id))
        mentions = input.mentions + mentions.filter { plugins.insert($0.id).inserted }
    }

    func sendCapturedDraft(_ input: ComposerInput, text: String) {
        let title = text.isEmpty ? input.attachments.first?.title ?? "Attachment" : text
        submitInput(input, title: title) { delivered in
            if !delivered { self.restoreDraft(input, text: text) }
        }
    }

    func finishFollowUp() {
        submitting = false
        failedStartRecovery?()
        failedStartRecovery = nil
    }

    /// Shows the input before any runtime round trip, whether it starts or steers a turn.
    func submitInput(_ input: ComposerInput, title: String, completed: @escaping (Bool) -> Void) {
        let steering = busy
        let priorStart = turnStart
        let existing = selected
        let choices = composerChoices
        let plan = agentPlan
        let chosen = chosenAgents != nil
        let directory = cwd
        let project = currentProject
        let clientID = UUID().uuidString
        var holder = existing.flatMap { threadStates[$0.id] }.flatMap { $0.resumed ? $0 : nil }
        func stage(_ request: ChatMessage) {
            if let holder { holder.hold(request) }
            else { outgoing.append((existing?.id, request)) }
            sentCount += 1
        }
        let immediate = input.message(id: clientID)
        if let immediate { stage(immediate) }
        else if !input.needsPreparation { completed(false); return }
        if steering { submitting = true }
        else {
            sending = true
            startingTurn = true
            cancelStartingTurn = false
        }
        notice = nil
        updateDisplay()
        let task = Task {
            var delivered = false
            var run: AgentRun?
            defer {
                outgoing.removeAll { $0.message.id == clientID }
                if !delivered {
                    holder?.withdraw(clientID)
                    run?.close()
                }
                if !steering {
                    startingTurn = false
                    sending = false
                    cancelStartingTurn = false
                    turnStart = nil
                }
                if !steering && !delivered && submitting {
                    failedStartRecovery = { completed(false) }
                } else {
                    completed(delivered)
                }
                if steering { finishFollowUp() }
                let current = holder ?? selected.flatMap { threadStates[$0.id] }
                current?.draft = draft
                current?.attachments = attachments
                current?.mentions = mentions
                updateDisplay()
            }
            do {
                if !steering && cancelStartingTurn { return }
                let input = try await input.prepared()
                if !steering && cancelStartingTurn { return }
                let request: ChatMessage
                if let immediate { request = immediate }
                else {
                    guard let message = input.message(id: clientID) else { throw DesktopError("The message is empty.") }
                    stage(message)
                    updateDisplay()
                    request = message
                }
                await priorStart?.value
                guard failedStartRecovery == nil else { return }
                let target = existing ?? (steering ? selected : nil)
                if steering && target == nil { throw DesktopError("The conversation could not be started.") }
                let peer: RuntimePeer
                if steering, let target, let existingRun = agentRuns[target.id] {
                    guard threadStates[target.id]?.turnID != nil, let active = existingRun.peers["parent"] else {
                        throw DesktopError("Waiting for subagents. Send your message when the parent resumes.")
                    }
                    peer = active
                } else if !steering, plan.mode != .automatic, chosen || !input.runsCommand(on: choices.harness) {
                    do {
                        try await loadAgentCatalogs(plan)
                        let group = try AgentRun(store: self, plan: plan, choices: choices, directory: directory,
                                                 roots: project?.roots ?? [], original: title)
                        run = group
                        peer = try await prepareRun(group, existing: target)
                    } catch where !chosen && !cancelStartingTurn {
                        // Nobody picked these for this message, so they must not hold it back.
                        run?.close()
                        run = nil
                        notice = "Default subagent settings weren’t applied. \(error.localizedDescription)"
                        peer = try await connect(choices.harness)
                    }
                } else { peer = try await connect(choices.harness) }
                if !steering && cancelStartingTurn { return }
                let (thread, state) = try await prepareThread(target, peer: peer, choices: choices, directory: directory,
                                                              project: project, title: title)
                run?.attach(thread)
                // Steers don't start a new turn, and some runtimes omit the user-item echo.
                defer { if delivered { state.recordPrompt(at: request.sentAt) } }
                if holder == nil {
                    state.hold(request)
                    holder = state
                    outgoing.removeAll { $0.message.id == clientID }
                }
                if !steering && cancelStartingTurn { return }
                let fields: JSONObject = ["threadId": thread.threadID, "clientUserMessageId": clientID]
                if let turnID = state.turnID {
                    guard steering else { throw DesktopError("This conversation already has a running turn.") }
                    var params = fields
                    params["expectedTurnId"] = turnID
                    do {
                        _ = try await peer.request("turn/steer", params, input: input)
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
                let payload = run.map { input.withAllocation($0.instruction) } ?? input
                let reply = try await peer.request("turn/start", params, input: payload)
                if !steering {
                    chosenAgents = nil
                    state.chosenAgents = nil
                }
                delivered = true
                if let pending = state.pendingTitle {
                    state.pendingTitle = nil
                    if chatDefaults.automaticTitles, !cancelStartingTurn,
                       let prompt = input.blocks.first?["text"] as? String, !prompt.isEmpty {
                        startTitle(pending, thread: thread, peer: peer, prompt: prompt)
                    }
                }
                let current = state.acknowledgeStart(reply)
                if current && !steering && cancelStartingTurn { stop() }
                savePendingProject(thread)
                await saveSettings(choices, of: thread)
            } catch { notice = error.localizedDescription }
        }
        if !steering { turnStart = task }
    }
}
