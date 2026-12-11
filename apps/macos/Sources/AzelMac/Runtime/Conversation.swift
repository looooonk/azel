import Foundation

final class ThreadViewState {
    var items: [ChatMessage] = []
    var activity = ConversationActivity()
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
    var images: [ComposerImage] = []
    var mentions: [ComposerPlugin] = []
    var queue: [QueuedMessage] = []
    var queueRevision = 0
    var goal: ComposerGoal?
    var goalRevision = 0
    var permission = "Ask for approval"
    var configuredPermissions: ConfiguredPermissions?
    /// The client ID of a request shown on sending that the runtime has yet to report.
    private(set) var outgoingID: String?
    /// The IDs the runtime gave the requests shown on sending, mapped to the IDs they are shown under.
    private var shownIDs: [String: String] = [:]

    /// Shows a request on sending, until the runtime's copy takes its place.
    func hold(_ request: ChatMessage) {
        outgoingID = request.id
        items.append(request)
    }

    /// Removes a request shown on sending that never reached the runtime.
    func withdraw(_ id: String) {
        guard outgoingID == id else { return }
        outgoingID = nil
        items.removeAll { $0.id == id }
    }

    func put(_ incoming: ChatMessage) {
        var item = incoming
        if let shown = shownIDs[item.id] {
            item.id = shown
        } else if item.role == .user, let outgoing = outgoingID, item.clientID == outgoing || item.clientID == nil {
            // Keeping the row's ID keeps the transcript from replacing a row that looks the same.
            shownIDs[item.id] = outgoing
            item.id = outgoing
            outgoingID = nil
        }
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

    private func namedAgents(_ agents: [DesktopAgent]) -> [DesktopAgent] { activity.named(agents) }

    /// Shows `history` in place of the messages shown so far.
    /// - Parameter subscribed: Whether the runtime now sends this thread's events, so its running turn continues here.
    func apply(_ history: ThreadHistory, subscribed: Bool = false) {
        outgoingID = nil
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
                let cache = turnSpeedHistory
                let saved = await Task.detached { cache.records(for: session.id) }.value
                state.speeds.merge(saved) { live, _ in live }
                let history = await ThreadHistory.read(raw, speeds: state.speeds)
                guard selectionVersion == generation else { return }
                state.apply(history)
                if session.harness == .codex {
                    Task { try? await readGoal(session, peer: peer) }
                }
                // Codex keeps a stopped turn's queue. A runtime without a queue store has nothing queued.
                Task { try? await refreshQueue(session.threadID, from: session.harness) }
                if restored?.permission == ConfiguredPermissions.title {
                    do { try await resolveConfiguredPermissions(of: session, in: state) }
                    catch { notice = error.localizedDescription }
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
        let streaming = state?.turnID == nil ? nil : state?.items.last?.id
        messages = (state?.items.compactMap { item in
            guard item.role == .assistant else { return item }
            let visible = TranscriptPresentation.assistantText(item.text, streaming: item.id == streaming)
            guard !visible.isEmpty || !item.assets.isEmpty else { return nil }
            var message = item
            message.text = visible
            return message
        } ?? []) + (outgoing.flatMap { $0.chat == selected?.id ? [$0.message] : nil } ?? [])
        activity = state?.activity ?? ConversationActivity()
        activeLabel = state?.activeLabel ?? "Working"
        liveOutputRate = state?.outputRate?.live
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
        let input = Self.turnInput(text, attachments: sentImages.map(\.input) + attachments.map(\.input))
        let clientID = UUID().uuidString
        // Resuming the chat and starting its runtime can take seconds before the runtime reports the request,
        // so the request shows at once and the composer empties.
        outgoing = ChatMessage.outgoing(id: clientID, input: input).map { (existing?.id, $0) }
        draft = ""
        images = []
        mentions = []
        sentCount += 1
        updateDisplay()
        turnStart = Task {
            var holder: ThreadViewState?
            var delivered = false
            defer {
                if !delivered {
                    outgoing = nil
                    holder?.withdraw(clientID)
                    restoreUnsent(text, images: sentImages, mentions: attachments)
                }
                startingTurn = false; sending = false; cancelStartingTurn = false; turnStart = nil; updateDisplay()
            }
            do {
                let peer = try await connect(source)
                if cancelStartingTurn { return }
                let (thread, state) = try await prepareThread(existing, peer: peer, choices: choices, directory: directory,
                                                              project: project, title: text.isEmpty ? "Image" : text)
                if let request = outgoing?.message {
                    state.hold(request)
                    outgoing = nil
                    holder = state
                }
                if cancelStartingTurn { return }
                guard state.turnID == nil else { throw DesktopError("This conversation already has a running turn.") }
                var turn = choices.turnParameters(roots: project?.roots ?? [])
                turn["threadId"] = thread.threadID
                turn["input"] = input
                turn["clientUserMessageId"] = clientID
                let reply = try await peer.request("turn/start", turn)
                delivered = true
                saveSettings(choices, of: thread)
                if let id = (reply["turn"] as? JSONObject)?["id"] as? String, id != state.lastFinishedTurnID { state.turnID = id }
                if cancelStartingTurn, state.turnID != nil { stop() }
                state.draft = draft
                state.images = images
                state.mentions = mentions
                savePendingProject(thread)
            } catch { notice = error.localizedDescription }
        }
    }

    /// Puts a request that never started its turn back in the composer, ahead of anything written since.
    private func restoreUnsent(_ text: String, images sent: [ComposerImage], mentions sentMentions: [ComposerPlugin]) {
        let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = current.isEmpty ? text : text + "\n\n" + draft
        images = sent + images
        mentions = sentMentions + mentions.filter { !sentMentions.contains($0) }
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
