import Foundation

final class ThreadViewState {
    var items: [ChatMessage] = []
    var activity = ConversationActivity()
    var turnID: String?
    var lastFinishedTurnID: String?
    var liveTurnStarted: Date?
    var activeLabel = "Working"
    var resumed = false
    var release: Task<Void, Never>?
    var draft = ""
    var model = ""
    var effort = ""
    var fastMode = false
    var planMode = false
    var images: [ComposerImage] = []
    var mentions: [ComposerPlugin] = []
    var queue: [QueuedMessage] = []
    var queueRevision = 0
    var goal: ComposerGoal?
    var goalRevision = 0
    var permission = "Ask for approval"
    var configuredPermissions: ConfiguredPermissions?

    func put(_ incoming: ChatMessage) {
        var item = incoming
        if !item.agents.isEmpty {
            // Spawn and status notifications may carry a name at different times.
            for index in items.indices where !items[index].agents.isEmpty {
                items[index].agents = namedAgents(items[index].agents)
            }
            item.agents = namedAgents(item.agents)
        }
        if item.role == .user && item.sentAt == nil { item.sentAt = liveTurnStarted }
        if let index = items.lastIndex(where: { $0.id == item.id }) {
            // Completions can omit aggregated output after the runtime has sent deltas.
            if item.text.isEmpty && (item.role == .tool || item.role == .assistant) {
                item.text = items[index].text
            }
            items[index] = item
        } else { items.append(item) }
    }

    private func namedAgents(_ agents: [DesktopAgent]) -> [DesktopAgent] {
        agents.map { original in
            var agent = original
            if let name = activity.agents[agent.id]?.name, !name.isEmpty { agent.name = name }
            return agent
        }
    }

    func applyHistory(_ raw: JSONObject, subscribed: Bool = false) {
        let turns = raw["turns"] as? [JSONObject] ?? []
        activity = ConversationActivity()
        for turn in turns {
            for item in turn["items"] as? [JSONObject] ?? [] { activity.record(item, cwd: raw["cwd"] as? String) }
        }
        items = turns.flatMap { turn in
            let start = (turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let entries = (turn["items"] as? [JSONObject] ?? []).compactMap(ChatMessage.fromItem).map { parsed in
                var item = parsed
                item.agents = namedAgents(item.agents)
                if item.role == .user && item.sentAt == nil { item.sentAt = start }
                return item
            }
            return entries + ChatMessage.turnEnding(turn)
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
        guard !sending, !submitting else { return }
        rememberSelection()
        selectionVersion += 1
        loading = false
        selected = nil
        draftProjectID = project?.id
        cwd = project?.roots.first ?? Self.defaultWorkspace.path
        draft = ""
        images = []
        mentions = []
        goal = nil
        notice = nil
        useChatDefaults()
        updateDisplay()
    }

    func open(_ session: DesktopSession) {
        guard !sending, !submitting else { return }
        if selected?.id == session.id && loading { return }
        rememberSelection(leaving: selected?.id != session.id)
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
        images = state.images
        mentions = state.mentions
        goal = state.goal
        model = state.model
        effort = state.effort
        fastMode = state.fastMode
        planMode = state.planMode
        permission = state.permission
        selectedPermissions = state.configuredPermissions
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
                if session.harness == .codex {
                    Task { try? await readGoal(session, peer: peer) }
                }
                // Codex keeps a stopped turn's queue. A runtime without a queue store has nothing queued.
                Task { try? await refreshQueue(session.threadID, from: session.harness) }
                if state.model.isEmpty {
                    if let saved = (reply["model"] ?? raw["model"]) as? String { model = saved }
                    if let saved = (reply["effort"] ?? raw["reasoningEffort"]) as? String { effort = saved }
                    if session.harness == .claude, let mode = reply["permissionMode"] as? String {
                        planMode = mode == "plan"
                        permission = ["acceptEdits": "Accept edits", "auto": "Approve for me",
                                      "bypassPermissions": "Full Access"][mode] ?? "Ask for approval"
                    }
                    if let fast = reply["fastMode"] as? Bool { fastMode = fast }
                    if let tier = reply["serviceTier"] as? String { fastMode = ["priority", "fast"].contains(tier) }
                    applyCatalog()
                }
                updateDisplay()
            } catch {
                if selectionVersion == generation { notice = error.localizedDescription }
            }
        }
    }

    private func rememberSelection(leaving: Bool = true) {
        guard let key = selected?.id, let state = threadStates[key] else { return }
        state.draft = draft
        state.images = images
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
        if !state.resumed, state.release == nil, state.turnID == nil {
            // Retain unsent settings and attachments, release the history until the next read.
            state.items = []
            state.activity = ConversationActivity()
        }
    }

    func releaseIfIdle(_ thread: DesktopSession) {
        guard let state = threadStates[thread.id], state.resumed, state.turnID == nil, state.goal?.status != "active",
              state.release == nil, let peer = peers[thread.harness] else { return }
        state.resumed = false
        state.release = Task {
            defer { state.release = nil }
            do {
                let method = thread.harness == .codex ? "thread/unsubscribe" : "thread/release"
                let reply = try await peer.request(method, ["threadId": thread.threadID])
                if reply["released"] as? Bool == false {
                    state.resumed = true
                } else if selected?.id != thread.id, state.turnID == nil {
                    state.items = []
                    state.activity = ConversationActivity()
                }
            } catch { /* A later resume arbitrates ownership with the runtime. */ }
        }
    }

    func updateDisplay() {
        let state = selected.flatMap { threadStates[$0.id] }
        messages = state?.items.compactMap { item in
            guard item.role == .assistant else { return item }
            let visible = TranscriptPresentation.assistantText(item.text, streaming: state?.turnID != nil && item.id == state?.items.last?.id)
            guard !visible.isEmpty || !item.assets.isEmpty else { return nil }
            var message = item
            message.text = visible
            return message
        } ?? []
        activity = state?.activity ?? ConversationActivity()
        activeLabel = state?.activeLabel ?? "Working"
        liveTurnStarted = state?.liveTurnStarted
        busy = startingTurn || state?.turnID != nil
        queue = state?.queue ?? []
        let prompt = approvals.first { prompt in
            guard let selected, selected.harness == prompt.harness, var id = prompt.threadID else { return false }
            var visited = Set<String>()
            while visited.insert(id).inserted {
                if selected.threadID == id || state?.activity.agents[id] != nil { return true }
                guard let parent = parentThreads["\(prompt.harness.rawValue)/\(id)"] else { break }
                id = parent
            }
            return false
        }
        // A prompt never changes after it arrives, and it is not Equatable, so every assignment would notify.
        if prompt?.id != approval?.id { approval = prompt }
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty, !busy, !loading, !sending, !submitting else { return }
        sending = true
        startingTurn = true
        cancelStartingTurn = false
        busy = true
        notice = nil
        let source = harness
        let choices = composerChoices
        let attachments = mentions
        let sentImages = images
        let directory = cwd
        let project = currentProject
        let existing = selected
        turnStart = Task {
            defer { startingTurn = false; sending = false; cancelStartingTurn = false; turnStart = nil; updateDisplay() }
            do {
                let peer = try await connect(source)
                if cancelStartingTurn { return }
                let (thread, state) = try await prepareThread(existing, peer: peer, choices: choices, directory: directory,
                                                              project: project, title: text.isEmpty ? "Image" : text)
                if cancelStartingTurn { return }
                guard state.turnID == nil else { throw DesktopError("This conversation already has a running turn.") }
                var turn = choices.turnParameters(roots: project?.roots ?? [])
                turn["threadId"] = thread.threadID
                turn["input"] = Self.turnInput(text, attachments: sentImages.map(\.input) + attachments.map(\.input))
                let reply = try await peer.request("turn/start", turn)
                if let id = (reply["turn"] as? JSONObject)?["id"] as? String, id != state.lastFinishedTurnID { state.turnID = id }
                if cancelStartingTurn, state.turnID != nil { stop() }
                clearSent(text, images: sentImages, mentions: attachments, from: state)
                savePendingProject(thread)
            } catch { notice = error.localizedDescription }
        }
    }

    func stop() {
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

}
