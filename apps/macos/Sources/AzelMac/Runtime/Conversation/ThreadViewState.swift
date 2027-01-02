import Foundation

/// One chat's transcript, running turn and composer, kept while another chat is open.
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
    private var echoes = PromptEchoes()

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
        echoes.expect(request.id)
        edit(from: items.count) { $0.append(request) }
    }

    func withdraw(_ id: String) {
        guard echoes.stopExpecting(id) else { return }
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
        item.id = echoes.displayID(for: item, among: items)
        if !item.agents.isEmpty {
            // Spawn and status notifications may carry a name at different times.
            for index in items.indices where !items[index].agents.isEmpty {
                let named = activity.named(items[index].agents)
                if named != items[index].agents {
                    edit(from: index) { $0[index].agents = named }
                }
            }
            item.agents = activity.named(item.agents)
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

    private func replaceTranscript(with items: [ChatMessage], activity: ConversationActivity) {
        echoes = PromptEchoes()
        self.activity = activity
        self.items = items
    }

    /// An inactive transcript will be read again on the next open. Keep
    /// the draft, queue and settings even when unsubscribe failed.
    func unloadHistory() {
        replaceTranscript(with: [], activity: ConversationActivity())
        speeds = [:]
    }

    /// Unloads a chat this app no longer follows. A subscription, a release in progress or a running turn still
    /// needs the transcript.
    func unloadIfReleased() {
        guard !resumed, release == nil, turnID == nil else { return }
        unloadHistory()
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
        replaceTranscript(with: history.items, activity: history.activity)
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
