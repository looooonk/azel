import Foundation

final class ThreadViewState {
    var items: [ChatMessage] = []
    var activity = ConversationActivity()
    var turnID: String?
    var lastFinishedTurnID: String?
    var resumed = false
    var release: Task<Void, Never>?
    var draft = ""
    var model = ""
    var effort = ""
    var permission = "Ask for approval"

    func put(_ item: ChatMessage) {
        if let index = items.lastIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
    }

    func applyHistory(_ raw: JSONObject, subscribed: Bool = false) {
        let turns = raw["turns"] as? [JSONObject] ?? []
        activity = ConversationActivity()
        for turn in turns {
            for item in turn["items"] as? [JSONObject] ?? [] { activity.record(item) }
        }
        items = turns.flatMap { turn in
            (turn["items"] as? [JSONObject] ?? []).compactMap(ChatMessage.fromItem)
        }
        if subscribed {
            let latest = turns.last
            turnID = latest?["status"] as? String == "inProgress" ? latest?["id"] as? String : nil
        }
    }
}

@MainActor
extension DesktopStore {
    func newChat(in project: DesktopProject? = nil) {
        guard !sending else { return }
        rememberSelection()
        selectionVersion += 1
        loading = false
        selected = nil
        draftProjectID = project?.id
        cwd = project?.roots.first ?? Self.defaultWorkspace.path
        draft = ""
        notice = nil
        permission = "Ask for approval"
        updateDisplay()
    }

    func open(_ session: DesktopSession) {
        guard !sending else { return }
        if selected?.id != session.id { rememberSelection() }
        selectionVersion += 1
        let generation = selectionVersion
        selected = session
        sessionIndex[session.id] = session
        harness = session.harness
        cwd = session.cwd
        draftProjectID = nil
        let state = threadStates[session.id] ?? ThreadViewState()
        threadStates[session.id] = state
        draft = state.draft
        model = state.model
        effort = state.effort
        permission = state.permission
        applyCatalog()
        loadCatalogIfNeeded(session.harness)
        updateDisplay()
        notice = nil
        if state.resumed { loading = false; return }
        loading = true
        Task {
            defer { if selectionVersion == generation { loading = false } }
            do {
                if let release = state.release { await release.value }
                let peer = try await connect(session.harness)
                // Read history without taking writer ownership from another Azel window.
                let reply = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
                guard selectionVersion == generation, let raw = reply["thread"] as? JSONObject else { return }
                state.applyHistory(raw)
                if let saved = raw["model"] as? String, models.contains(where: { $0.id == saved }) { chooseModel(saved) }
                if let saved = raw["reasoningEffort"] as? String { effort = saved }
                updateDisplay()
            } catch {
                if selectionVersion == generation { notice = error.localizedDescription }
            }
        }
    }

    private func rememberSelection() {
        guard let key = selected?.id, let state = threadStates[key] else { return }
        state.draft = draft
        state.model = model
        state.effort = effort
        state.permission = permission
        if let thread = selected { releaseIfIdle(thread) }
        // Unopened histories can be re-read from their authoritative store.
        if !state.resumed, state.release == nil, state.turnID == nil, draft.isEmpty { threadStates.removeValue(forKey: key) }
    }

    func releaseIfIdle(_ thread: DesktopSession) {
        guard let state = threadStates[thread.id], state.resumed, state.turnID == nil,
              state.release == nil, let peer = peers[thread.harness] else { return }
        state.resumed = false
        state.release = Task {
            defer { state.release = nil }
            do {
                let method = thread.harness == .codex ? "thread/unsubscribe" : "thread/release"
                let reply = try await peer.request(method, ["threadId": thread.threadID])
                if reply["released"] as? Bool == false { state.resumed = true }
            } catch { /* A later resume arbitrates ownership with the runtime. */ }
        }
    }

    func updateDisplay() {
        let state = selected.flatMap { threadStates[$0.id] }
        messages = state?.items ?? []
        busy = sending || state?.turnID != nil
        if let current = approval, approvals.contains(where: { $0.id == current.id }) { return }
        approval = approvals.first { prompt in
            prompt.harness == harness && (prompt.threadID == nil || prompt.threadID == selected?.threadID)
        } ?? approvals.first
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy, !loading, !sending else { return }
        sending = true
        busy = true
        notice = nil
        let source = harness
        let chosenModel = model
        let chosenEffort = effort
        let mode = permission
        let directory = cwd
        let project = currentProject
        let existing = selected
        Task {
            defer { sending = false; updateDisplay() }
            do {
                let peer = try await connect(source)
                let state: ThreadViewState
                let thread: DesktopSession
                var start: JSONObject = [:]
                if !chosenModel.isEmpty { start["model"] = chosenModel }
                if source == .claude {
                    start["permissionMode"] = claudeMode(mode)
                    if !chosenEffort.isEmpty { start["effort"] = chosenEffort }
                } else {
                    start["approvalPolicy"] = "on-request"
                    start["sandbox"] = mode == "Read only" ? "read-only" : "workspace-write"
                }
                if let existing {
                    thread = existing
                    state = threadStates[thread.id] ?? ThreadViewState()
                    threadStates[thread.id] = state
                    if let release = state.release { await release.value }
                    if !state.resumed {
                        start["threadId"] = thread.threadID
                        let reply = try await peer.request("thread/resume", start)
                        if let raw = reply["thread"] as? JSONObject { state.applyHistory(raw, subscribed: true) }
                        state.resumed = true
                        if state.turnID != nil { throw DesktopError("This conversation already has a running turn.") }
                    }
                } else {
                    if directory == Self.defaultWorkspace.path {
                        try FileManager.default.createDirectory(at: Self.defaultWorkspace, withIntermediateDirectories: true)
                    }
                    start["cwd"] = directory
                    if let roots = project?.roots, roots.count > 1 {
                        start["workspaceRoots"] = roots
                    }
                    let reply = try await peer.request("thread/start", start)
                    guard let raw = reply["thread"] as? JSONObject,
                          var newSession = DesktopSession(raw, harness: source) else {
                        throw DesktopError("The runtime returned an invalid conversation.")
                    }
                    newSession.title = String(text.prefix(90))
                    newSession.updatedAt = Date()
                    newSession.projectID = project?.id
                    thread = newSession
                    state = threadStates[thread.id] ?? ThreadViewState()
                    state.resumed = true
                    threadStates[thread.id] = state
                    if let project { pendingProjects[thread.id] = project.id }
                    sessionIndex[thread.id] = thread
                    selected = thread
                    rebuildSessions()
                }

                var turn: JSONObject = [
                    "threadId": thread.threadID,
                    "input": [["type": "text", "text": text, "text_elements": []] as JSONObject],
                ]
                if !chosenModel.isEmpty { turn["model"] = chosenModel }
                if !chosenEffort.isEmpty { turn["effort"] = chosenEffort }
                if source == .claude {
                    turn["permissionMode"] = claudeMode(mode)
                } else {
                    turn["approvalPolicy"] = "on-request"
                    if mode == "Read only" {
                        turn["sandboxPolicy"] = ["type": "readOnly", "networkAccess": false] as JSONObject
                    } else {
                        turn["sandboxPolicy"] = ["type": "workspaceWrite", "writableRoots": project?.roots ?? [], "networkAccess": false,
                                                 "excludeTmpdirEnvVar": false, "excludeSlashTmp": false] as JSONObject
                    }
                }
                let reply = try await peer.request("turn/start", turn)
                if let id = (reply["turn"] as? JSONObject)?["id"] as? String, id != state.lastFinishedTurnID { state.turnID = id }
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
                state.draft = draft
                if let projectID = pendingProjects[thread.id] {
                    Task {
                        do {
                            let manager = try await connect(.claude)
                            _ = try await manager.request("project/assign", ["projectId": projectID, "harness": source.rawValue, "threadId": thread.threadID])
                            try await fetchProjects(manager)
                            pendingProjects[thread.id] = nil
                        } catch { notice = "Could not save this chat’s project: \(error.localizedDescription)" }
                    }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    func stop() {
        guard let thread = selected, let id = threadStates[thread.id]?.turnID else { return }
        Task {
            do {
                let peer = try await connect(thread.harness)
                _ = try await peer.request("turn/interrupt", ["threadId": thread.threadID, "turnId": id])
            } catch { notice = error.localizedDescription }
        }
    }

    private func claudeMode(_ name: String) -> String {
        switch name {
        case "Plan mode": return "plan"
        case "Accept edits": return "acceptEdits"
        default: return "default"
        }
    }
}
