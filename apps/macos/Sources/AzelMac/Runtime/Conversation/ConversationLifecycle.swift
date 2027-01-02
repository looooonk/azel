import Foundation

/// Opening, leaving and stopping chats.
@MainActor
extension DesktopStore {
    var canChangeChat: Bool { !sending && !submitting }

    func newChat(in project: DesktopProject? = nil) {
        guard canChangeChat else { return }
        rememberSelection()
        selectionVersion += 1
        loading = false
        selected = nil
        draftProjectID = project?.id
        cwd = project?.roots.first ?? Self.defaultWorkspace.path
        showDraft(of: ThreadViewState())
        codexExtras = nil
        notice = nil
        useChatDefaults()
        updateDisplay()
    }

    func open(_ session: DesktopSession) {
        guard canChangeChat else { return }
        if selected?.id == session.id && loading { return }
        rememberSelection(leaving: selected?.id != session.id)
        selectionVersion += 1
        let generation = selectionVersion
        selected = session
        if sessionIndex[session.id] == nil {
            // A search result can fall outside the loaded pages.
            sessionIndex[session.id] = session
            rebuildSessions()
        }
        unread.remove(session.id)
        harness = session.harness
        cwd = session.cwd
        draftProjectID = nil
        let known = threadStates[session.id]
        let state = known ?? ThreadViewState()
        threadStates[session.id] = state
        if known == nil { state.savedSettings = .pending }
        showDraft(of: state)
        showSettings(state)
        loadCatalogIfNeeded(session.harness)
        updateDisplay()
        notice = nil
        if state.resumed { loading = false; return }
        loading = true
        Task { await loadHistory(of: session, into: state, generation: generation) }
    }

    /// Reads a chat that was just opened. Selecting another chat advances `selectionVersion` past
    /// `generation`, and every step after a suspension stops there.
    private func loadHistory(of session: DesktopSession, into state: ThreadViewState, generation: Int) async {
        defer { if selectionVersion == generation { loading = false } }
        do {
            if let release = state.release { await release.value }
            guard selectionVersion == generation, !state.resumed else { return }
            // Keep this pending on the state if a quick selection
            // change interrupts the first lookup.
            if state.savedSettings == .pending {
                let restored = await chatSettings.settings(for: session.id)
                guard selectionVersion == generation else { return }
                state.savedSettings = restored == nil ? .missing : .restored
                if let restored {
                    restored.apply(to: state, harness: session.harness)
                    showSettings(state)
                }
            }
            let peer = try await connect(session.harness)
            guard selectionVersion == generation else { return }
            let cache = turnSpeedHistory
            let saved = Task.detached(priority: .userInitiated) { cache.records(for: session.id) }
            defer { saved.cancel() }
            // Read history without taking writer ownership from another Azel window.
            let snapshot = try await peer.readThread(["threadId": session.threadID], pages: state.usesHistoryPages)
            guard selectionVersion == generation else { return }
            state.usesHistoryPages = snapshot.paged
            let records = await saved.value
            guard selectionVersion == generation else { return }
            state.speeds.merge(records) { live, _ in live }
            let history = try await snapshot.history(peer: peer, speeds: state.speeds) {
                self.selectionVersion == generation
            }
            guard selectionVersion == generation else { return }
            state.apply(history)
            // Make the history readable while folder permissions load.
            // Sending still waits for the full restore to finish.
            updateDisplay()
            if session.harness == .codex {
                Task { try? await readGoal(session, peer: peer) }
            }
            // Codex keeps a stopped turn's queue. A runtime without a queue store has nothing queued.
            Task { try? await refreshQueue(session.threadID, from: session.harness) }
            if state.permission == ConfiguredPermissions.title, state.configuredPermissions == nil {
                do { try await resolveConfiguredPermissions(of: session, in: state) }
                catch { if selectionVersion == generation { notice = error.localizedDescription } }
                guard selectionVersion == generation else { return }
                permission = state.permission
                selectedPermissions = state.configuredPermissions
            }
            if state.savedSettings == .missing, state.model.isEmpty { showSettings(from: snapshot, harness: session.harness) }
        } catch {
            if selectionVersion == generation { notice = error.localizedDescription }
        }
    }

    func releaseIfIdle(_ thread: DesktopSession) {
        guard agentRuns[thread.id] == nil, let state = threadStates[thread.id], state.resumed, !state.generatingTitle, state.turnID == nil, state.goal?.status != "active",
              state.release == nil, let peer = peers[thread.harness] else { return }
        state.resumed = false
        state.release = Task {
            defer {
                state.release = nil
                if selected?.id != thread.id { state.unloadIfReleased() }
            }
            do {
                let method = thread.harness == .codex ? "thread/unsubscribe" : "thread/release"
                let reply = try await peer.request(method, ["threadId": thread.threadID])
                if !peer.closed, reply["released"] as? Bool == false {
                    state.resumed = true
                }
            } catch { /* A later resume arbitrates ownership with the runtime. */ }
        }
    }

    func stop() {
        if let selected, let run = agentRuns[selected.id] { run.cancel(); return }
        guard let thread = selected, let id = threadStates[thread.id]?.turnID else {
            if startingTurn { cancelStartingTurn = true }
            return
        }
        Task {
            do {
                let peer = try await connect(thread.harness)
                _ = try await peer.request("turn/interrupt", ["threadId": thread.threadID, "turnId": id])
            } catch { notice = error.localizedDescription }
        }
    }

    private func rememberSelection(leaving: Bool = true) {
        guard let key = selected?.id, let state = threadStates[key] else { return }
        state.draft = draft
        state.chosenAgents = chosenAgents
        // A retry that opens a copy has already consumed the source edit.
        state.editingPrompt = editingPrompt?.saving == true ? nil : editingPrompt
        state.attachments = attachments
        state.mentions = mentions
        if !loading {
            state.model = model
            state.effort = effort
            state.fastMode = fastMode
            state.planMode = planMode
            state.permission = permission
            state.configuredPermissions = selectedPermissions
        }
        guard leaving else { return }
        if let thread = selected { releaseIfIdle(thread) }
        state.unloadIfReleased()
    }

    private func showDraft(of state: ThreadViewState) {
        draft = state.draft
        chosenAgents = state.chosenAgents
        editingPrompt = state.editingPrompt
        state.editingPrompt = nil
        attachments = state.attachments
        mentions = state.mentions
        goal = state.goal
    }

    private func showSettings(_ state: ThreadViewState) {
        model = state.model
        effort = state.effort
        fastMode = state.fastMode
        planMode = state.planMode
        permission = state.permission
        selectedPermissions = state.configuredPermissions
        applyCatalog()
    }

    /// Shows the settings the runtime reported, for a chat Azel has saved none for.
    private func showSettings(from snapshot: ThreadSnapshot, harness: Harness) {
        let reply = snapshot.reply, raw = snapshot.thread
        if let saved = (reply["model"] ?? raw["model"]) as? String { model = saved }
        if let saved = (reply["effort"] ?? raw["reasoningEffort"]) as? String { effort = saved }
        if harness.bridged, let mode = reply["permissionMode"] as? String {
            planMode = mode == "plan"
            permission = ["acceptEdits": "Accept edits", "auto": "Approve for me",
                          "bypassPermissions": "Full Access"][mode] ?? "Ask for approval"
        }
        if let fast = reply["fastMode"] as? Bool { fastMode = fast }
        if let tier = reply["serviceTier"] as? String { fastMode = ["priority", "fast"].contains(tier) }
        applyCatalog()
    }
}
