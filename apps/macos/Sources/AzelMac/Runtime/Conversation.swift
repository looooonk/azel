import Foundation

final class ThreadViewState {
    /// Number of raw items through the last separator already displayed. Untracked
    /// edits (history replacement, withdrawal, agent renames) invalidate the prefix.
    var displayedThrough = 0
    var items: [ChatMessage] = [] {
        didSet { displayedThrough = 0 }
    }

    private func edit(from index: Int, _ change: (inout [ChatMessage]) -> Void) {
        let boundary = displayedThrough
        change(&items)
        if index >= boundary { displayedThrough = boundary }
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
    var attachments: [ComposerAttachment] = []
    var mentions: [ComposerPlugin] = []
    var queue: [QueuedMessage] = []
    var queueRevision = 0
    var goal: ComposerGoal?
    var goalRevision = 0
    var permission = "Ask for approval"
    var configuredPermissions: ConfiguredPermissions?
    /// Runtime echoes can arrive after another steer has already been sent.
    private var pendingIDs: [String] = []
    private var shownIDs: [String: String] = [:]

    /// A turn may already have completed, or the next one started, before
    /// the response to turn/start reaches its caller.
    /// Returns whether the acknowledged turn is still the one a pending stop should interrupt.
    @discardableResult
    func acknowledgeStart(_ reply: JSONObject) -> Bool {
        guard let id = (reply["turn"] as? JSONObject)?["id"] as? String else { return false }
        if let turnID { return turnID == id }
        guard id != lastFinishedTurnID else { return false }
        turnID = id
        return true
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
                items[index].agents = namedAgents(items[index].agents)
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
    }

    private func namedAgents(_ agents: [DesktopAgent]) -> [DesktopAgent] { activity.named(agents) }

    /// Shows `history` in place of the messages shown so far.
    /// - Parameter subscribed: Whether the runtime now sends this thread's events, so its running turn continues here.
    func apply(_ history: ThreadHistory, subscribed: Bool = false) {
        pendingIDs = []
        shownIDs = [:]
        activity = history.activity
        items = history.items
        if subscribed { turnID = history.runningTurn }
    }

    func applyHistory(_ raw: JSONObject, subscribed: Bool = false) {
        apply(ThreadHistory(raw, speeds: speeds), subscribed: subscribed)
    }
}

/// A conversation as the runtime saved it, read into the messages and activity the transcript shows.
struct ThreadHistory {
    let items: [ChatMessage]
    let activity: ConversationActivity
    /// The turn that was still running when the history was read.
    let runningTurn: String?

    /// Reads the thread of a `thread/read` or `thread/resume` result.
    init(_ raw: JSONObject, speeds: [String: TurnSpeedRecord] = [:]) {
        // Bridging items from Foundation took most of the time to read a long history, so each turn's are bridged once.
        let turns = (raw["turns"] as? [JSONObject] ?? []).map { turn in (turn: turn, items: turn["items"] as? [JSONObject] ?? []) }
        let cwd = raw["cwd"] as? String
        var activity = ConversationActivity()
        for turn in turns {
            for item in turn.items { activity.record(item, cwd: cwd) }
        }
        items = turns.flatMap { turn in
            let start = (turn.turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let entries = turn.items.compactMap(ChatMessage.fromItem).map { parsed in
                var item = parsed
                item.agents = activity.named(item.agents)
                if item.role == .user && item.sentAt == nil { item.sentAt = start }
                return item
            }
            let record = (turn.turn["id"] as? String).flatMap { speeds[$0] }
            let matched = record.flatMap { $0.matches(turn.turn, messages: entries[...]) ? $0 : nil }
            return entries + ChatMessage.turnEnding(turn.turn, speed: matched?.speed, savedDuration: matched?.durationMs)
        }
        self.activity = activity
        let latest = turns.last?.turn
        runningTurn = latest?["status"] as? String == "inProgress" ? latest?["id"] as? String : nil
    }

    /// Reads `raw` off the main thread. A history of thousands of items took tens of milliseconds to read.
    static func read(_ raw: JSONObject, speeds: [String: TurnSpeedRecord] = [:]) async -> Self {
        await Task.detached(priority: .userInitiated) { Self(raw, speeds: speeds) }.value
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
        attachments = []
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
        unread.remove(session.id)
        harness = session.harness
        cwd = session.cwd
        draftProjectID = nil
        let known = threadStates[session.id]
        let state = known ?? ThreadViewState()
        threadStates[session.id] = state
        // A chat this run hasn't opened takes the settings its latest turn ran with, which the runtime can't report.
        let restored = known == nil ? chatSettings.settings(for: session.id) : nil
        restored?.apply(to: state, harness: session.harness)
        draft = state.draft
        attachments = state.attachments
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
                guard selectionVersion == generation, !state.resumed else { return }
                let peer = try await connect(session.harness)
                guard selectionVersion == generation else { return }
                let cache = turnSpeedHistory
                let saved = Task.detached(priority: .userInitiated) { cache.records(for: session.id) }
                defer { saved.cancel() }
                // Read history without taking writer ownership from another Azel window.
                let reply = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
                guard selectionVersion == generation, let raw = reply["thread"] as? JSONObject else { return }
                let records = await saved.value
                guard selectionVersion == generation else { return }
                state.speeds.merge(records) { live, _ in live }
                let history = await ThreadHistory.read(raw, speeds: state.speeds)
                guard selectionVersion == generation else { return }
                state.apply(history)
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
                if restored == nil, state.model.isEmpty {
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
                updateDisplay()
            } catch {
                if selectionVersion == generation { notice = error.localizedDescription }
            }
        }
    }

    private func rememberSelection(leaving: Bool = true) {
        guard let key = selected?.id, let state = threadStates[key] else { return }
        state.draft = draft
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
        renderTask?.cancel()
        renderTask = nil
        let openQuestions = Set(approvals.compactMap { prompt -> String? in
            guard case let .assistant(id) = prompt.source, prompt.threadID == selected?.threadID,
                  prompt.harness == selected?.harness else { return nil }
            return id
        })
        displayTranscript(state, hiding: openQuestions)
        activity = state?.activity ?? ConversationActivity()
        activeLabel = state?.activeLabel ?? "Working"
        liveOutputRate = state?.outputRate?.live
        liveTurnStarted = state?.liveTurnStarted
        busy = startingTurn || state?.turnID != nil
        queue = state?.queue ?? []
        let prompt = approvals.first { prompt in
            guard let selected, selected.harness == prompt.harness else { return false }
            var id = prompt.threadID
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
