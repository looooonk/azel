import Foundation

final class ThreadViewState {
    // Only set by thread/start. Loading a transcript never arms title generation.
    var pendingTitle: NewChatTitle?
    var generatingTitle = false
    /// Number of raw items through the last separator already displayed. Untracked
    /// edits (history replacement, withdrawal, agent renames) invalidate the prefix.
    var displayedThrough = 0
    /// First raw item of the last two runs of an unfinished turn. Only edits
    /// after this item can keep the split before it intact.
    var displayedTailStart: Int?
    var items: [ChatMessage] = [] {
        didSet {
            displayedThrough = 0
            displayedTailStart = nil
        }
    }

    private func edit(from index: Int, _ change: (inout [ChatMessage]) -> Void) {
        let boundary = displayedThrough
        let tail = displayedTailStart
        change(&items)
        if index >= boundary { displayedThrough = boundary }
        // A separator assigns a final reply and may fold the whole turn.
        if let tail, index > tail, items[index].role != .separator { displayedTailStart = tail }
    }

    func appendDelta(_ delta: String, at index: Int) {
        edit(from: index) { $0[index].text.append(delta) }
    }

    var activity = ConversationActivity()
    var seenQuestions: Set<String> = []
    var turnID: String? {
        didSet { if outputRate?.id != turnID { outputRate = nil } }
    }
    var outputRate: TurnOutputRate?
    var speeds: [String: TurnSpeedRecord] = [:]
    var lastTotalOutput: Int?
    private var finishedTurns: [String] = []
    var liveTurnStarted: Date?
    /// Keep prompt order even after an idle chat releases its transcript.
    private(set) var lastPromptAt: Date?
    var activeLabel = "Working"
    // Claude writes a fork to disk on its first turn. Until then, the
    // inherited turn IDs still refer to the original stored conversation.
    var unsentForkSource: String?
    var resumed = false
    var usesHistoryPages = false
    enum SavedSettings { case pending, missing, restored }
    var savedSettings: SavedSettings = .missing
    var release: Task<Void, Never>?
    var draft = ""
    var chosenAgents: AgentPlan?
    var editingPrompt: PromptEdit?
    var model = ""
    var effort = ""
    var fastMode = false
    var planMode = false
    var attachments: [ComposerAttachment] = []
    var mentions: [ComposerPlugin] = []
    var queue: [QueuedMessage] = []
    var drainingAgents = false
    var queueRevision = 0
    var queueRead: Task<Void, Error>?
    var goal: ComposerGoal?
    var goalRevision = 0
    var permission = "Ask for approval"
    var configuredPermissions: ConfiguredPermissions?
    /// Runtime echoes can arrive after another steer has already been sent.
    private var pendingIDs: [String] = []
    private var shownIDs: [String: String] = [:]

    /// Some providers omit turn IDs. When there is one, don't let a late
    /// notification change a newer turn or append past its own separator.
    func acceptsEvent(for id: String?) -> Bool {
        guard let id, !id.isEmpty else { return true }
        if let turnID { return turnID == id }
        return !finishedTurns.contains(id)
    }

    func hasFinished(_ id: String) -> Bool { finishedTurns.contains(id) }

    func recordFinish(_ id: String) {
        unsentForkSource = nil
        // Only recent IDs can have events still in flight. Avoid retaining
        // every turn for every closed chat for the life of the app.
        if finishedTurns.count == 8 { finishedTurns.removeFirst() }
        finishedTurns.append(id)
    }

    /// A turn may already have completed, or the next one started, before
    /// the response to turn/start reaches its caller.
    /// Returns whether the acknowledged turn is still the one a pending stop should interrupt.
    @discardableResult
    func acknowledgeStart(_ reply: JSONObject) -> Bool {
        guard let id = (reply["turn"] as? JSONObject)?["id"] as? String else { return false }
        if let turnID { return turnID == id }
        guard acceptsEvent(for: id) else { return false }
        turnID = id
        return true
    }

    func recordPrompt(at date: Date?) {
        guard let date, date > (lastPromptAt ?? .distantPast) else { return }
        lastPromptAt = date
    }

    func hold(_ request: ChatMessage) {
        pendingIDs.append(request.id)
        edit(from: items.count) { $0.append(request) }
    }

    func withdraw(_ id: String) {
        guard pendingIDs.contains(id) else { return }
        pendingIDs.removeAll { $0 == id }
        items.removeAll { $0.id == id }
    }

    func put(_ incoming: ChatMessage) {
        let item = resolved(incoming)
        put(item, at: items.lastIndex { $0.id == item.id })
    }

    /// A completed turn can replay hundreds of items already on screen.
    /// Index them just for this merge, retaining the last match for repeated IDs.
    func putBatch(_ incoming: [ChatMessage]) {
        guard incoming.count > 16 else {
            for item in incoming { put(item) }
            return
        }
        var offsets = [String: Int](minimumCapacity: items.count)
        for index in items.indices { offsets[items[index].id] = index }
        for message in incoming {
            let item = resolved(message)
            let index = offsets[item.id]
            if index == nil { offsets[item.id] = items.count }
            put(item, at: index)
        }
    }

    private func resolved(_ incoming: ChatMessage) -> ChatMessage {
        var item = incoming
        if let shown = shownIDs[item.id] {
            item.id = shown
        } else if item.role == .user, !pendingIDs.isEmpty {
            // Older runtimes may omit clientId. Match the oldest identical pending request
            // only for a new item, so replaying an earlier message cannot consume a steer.
            var match = item.clientID ?? item.id
            if item.clientID == nil, !pendingIDs.contains(match), !items.contains(where: { $0.id == item.id }),
               let pending = items.first(where: { pendingIDs.contains($0.id) && $0.text == item.text
                   && $0.assets.map(\.bytes) == item.assets.map(\.bytes)
                   && $0.assets.filter { $0.bytes == nil } == item.assets.filter { $0.bytes == nil } }) {
                match = pending.id
            }
            if pendingIDs.contains(match) {
                pendingIDs.removeAll { $0 == match }
                shownIDs[item.id] = match
                item.id = match
            }
        }
        if !item.agents.isEmpty {
            // Spawn and status notifications may carry a name at different times.
            for index in items.indices where !items[index].agents.isEmpty {
                let named = namedAgents(items[index].agents)
                if named != items[index].agents {
                    edit(from: index) { $0[index].agents = named }
                }
            }
            item.agents = namedAgents(item.agents)
        }
        return item
    }

    private func put(_ incoming: ChatMessage, at index: Int?) {
        var item = incoming
        if let index {
            // Completions can omit aggregated output after the runtime has sent deltas.
            if item.text.isEmpty && (item.role == .tool || item.role == .assistant) {
                item.text = items[index].text
            }
            if item.role == .user {
                if item.sentAt == nil { item.sentAt = items[index].sentAt }
                // Identical embedded images in a runtime echo have server-side
                // IDs. Keep the existing thumbnail alive instead of flashing a
                // placeholder and decoding it again.
                let previous = items[index].assets
                for i in item.assets.indices where previous.indices.contains(i) {
                    if let bytes = previous[i].bytes, item.assets[i].bytes == bytes {
                        item.assets[i] = previous[i]
                    }
                }
            }
            edit(from: index) { $0[index] = item }
        } else {
            if item.role == .user && item.sentAt == nil { item.sentAt = liveTurnStarted }
            edit(from: items.count) { $0.append(item) }
        }
        if item.role == .user { recordPrompt(at: item.sentAt) }
    }

    private func namedAgents(_ agents: [DesktopAgent]) -> [DesktopAgent] { activity.named(agents) }

    /// An inactive transcript will be read again on the next open. Keep
    /// the draft, queue and settings even when unsubscribe failed.
    func unloadHistory() {
        items = []
        speeds = [:]
        activity = ConversationActivity()
        pendingIDs = []
        shownIDs = [:]
    }

    /// Interrupted turns can omit the final item packets, even in the turn replay.
    func finishPendingTools(status: String) {
        for index in items.indices.reversed() {
            if items[index].role == .separator { break }
            if items[index].toolStatus == "inProgress" {
                edit(from: index) { $0[index].toolStatus = status }
            }
        }
    }

    func disconnect() {
        finishPendingTools(status: "disconnected")
        turnID = nil
        resumed = false
        liveTurnStarted = nil
        activeLabel = "Working"
        lastTotalOutput = nil
    }

    /// Shows `history` in place of the messages shown so far.
    /// - Parameter subscribed: Whether the runtime now sends this thread's events, so its running turn continues here.
    func apply(_ history: ThreadHistory, subscribed: Bool = false) {
        pendingIDs = []
        shownIDs = [:]
        activity = history.activity
        items = history.items
        recordPrompt(at: items.last(where: { $0.role == .user })?.sentAt)
        if subscribed {
            turnID = history.runningTurn?.id
            liveTurnStarted = history.runningTurn?.startedAt
        }
    }

    func applyHistory(_ raw: JSONObject, subscribed: Bool = false) {
        apply(ThreadHistory(raw, speeds: speeds), subscribed: subscribed)
    }
}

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
        draft = ""
        chosenAgents = nil
        editingPrompt = nil
        attachments = []
        mentions = []
        goal = nil
        codexExtras = nil
        notice = nil
        useChatDefaults()
        updateDisplay()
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
        draft = state.draft
        chosenAgents = state.chosenAgents
        editingPrompt = state.editingPrompt
        state.editingPrompt = nil
        attachments = state.attachments
        mentions = state.mentions
        goal = state.goal
        showSettings(state)
        loadCatalogIfNeeded(session.harness)
        updateDisplay()
        notice = nil
        if state.resumed { loading = false; return }
        loading = true
        Task {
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
                let reply = snapshot.reply, raw = snapshot.thread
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
                if state.savedSettings == .missing, state.model.isEmpty {
                    if let saved = (reply["model"] ?? raw["model"]) as? String { model = saved }
                    if let saved = (reply["effort"] ?? raw["reasoningEffort"]) as? String { effort = saved }
                    if session.harness.bridged, let mode = reply["permissionMode"] as? String {
                        planMode = mode == "plan"
                        permission = ["acceptEdits": "Accept edits", "auto": "Approve for me",
                                      "bypassPermissions": "Full Access"][mode] ?? "Ask for approval"
                    }
                    if let fast = reply["fastMode"] as? Bool { fastMode = fast }
                    if let tier = reply["serviceTier"] as? String { fastMode = ["priority", "fast"].contains(tier) }
                    applyCatalog()
                }
            } catch {
                if selectionVersion == generation { notice = error.localizedDescription }
            }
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
        if !state.resumed, state.release == nil, state.turnID == nil {
            state.unloadHistory()
        }
    }

    func releaseIfIdle(_ thread: DesktopSession) {
        guard agentRuns[thread.id] == nil, let state = threadStates[thread.id], state.resumed, !state.generatingTitle, state.turnID == nil, state.goal?.status != "active",
              state.release == nil, let peer = peers[thread.harness] else { return }
        state.resumed = false
        state.release = Task {
            defer {
                state.release = nil
                if selected?.id != thread.id, !state.resumed, state.turnID == nil { state.unloadHistory() }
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

    /// The sidebar and the composer should point to the same request, including a child agent's.
    func pendingPrompt(for session: DesktopSession) -> ApprovalPrompt? {
        // A child waiting on its parent should never hide a question for the user.
        var pendingReview: ApprovalPrompt?
        for prompt in approvals {
            guard belongs(prompt, to: session) else { continue }
            if prompt.review == nil { return prompt }
            if pendingReview == nil { pendingReview = prompt }
        }
        return pendingReview
    }

    private func belongs(_ prompt: ApprovalPrompt, to session: DesktopSession) -> Bool {
        if let run = agentRuns[session.id], prompt.id.hasPrefix(run.record.id.uuidString + "/") { return true }
        guard session.harness == prompt.harness else { return false }
        var id = prompt.threadID
        var visited = Set<String>()
        while visited.insert(id).inserted {
            if session.threadID == id || threadStates[session.id]?.activity.agents[id] != nil { return true }
            guard let parent = parentThreads["\(prompt.harness.rawValue)/\(id)"] else { break }
            id = parent
        }
        return false
    }

    func updateDisplay() {
        let state = selected.flatMap { threadStates[$0.id] }
        renderTask?.cancel()
        renderTask = nil
        let openQuestions = Set(approvals.compactMap { prompt -> String? in
            guard case let .assistant(id) = prompt.source, prompt.threadID == selected?.threadID,
                  prompt.harness == selected?.harness else { return nil }
            return id
        })
        displayTranscript(state, hiding: openQuestions)
        var visibleActivity = state?.activity ?? ConversationActivity()
        if let selected { addAgents(to: &visibleActivity, for: selected.id) }
        activity = visibleActivity
        activeLabel = state?.activeLabel ?? "Working"
        liveOutputRate = state?.outputRate?.live
        liveTurnStarted = state?.liveTurnStarted
        let run = selected.flatMap { agentRuns[$0.id] }
        busy = startingTurn || state?.turnID != nil || run != nil || state?.drainingAgents == true
        if let run, state?.turnID == nil { activeLabel = run.awaitingTitle ? "Naming chat" : "Waiting for subagents" }
        queue = state?.queue ?? []
        let prompt = selected.flatMap { pendingPrompt(for: $0) }
        // A review can pass to the user without changing the provider's ID.
        if prompt?.id != approval?.id || prompt?.review?.id != approval?.review?.id { approval = prompt }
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

}
