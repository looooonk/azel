import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class DesktopStore {
    var sessions: [DesktopSession] = []
    var projects: [DesktopProject] = []
    var selected: DesktopSession?
    var editingPrompt: PromptEdit?
    /// Keep a single presentation copy. Only transcript export needs a flat list.
    private(set) var turns: [TranscriptTurn] = []
    @ObservationIgnored private weak var displayedState: ThreadViewState?
    @ObservationIgnored private var displayedQuestions: Set<String> = []

    var messages: [ChatMessage] {
        get {
            var result: [ChatMessage] = []
            for turn in turns {
                result.append(contentsOf: turn.messages)
                if let ending = turn.ending { result.append(ending) }
            }
            return result
        }
        set {
            displayedState = nil
            turns = TranscriptTurn.partition(newValue, splittingAtRequests: true, reusing: turns)
        }
    }

    /// A separator ends an independent group of rows. Changes after it cannot affect
    /// how those rows split or which reply signs the turn.
    func displayTranscript(_ state: ThreadViewState?, hiding questions: Set<String>) {
        let reuse = displayedState === state && displayedQuestions == questions
        var boundary = reuse ? state?.displayedThrough ?? 0 : 0
        let tail = reuse ? state?.displayedTailStart : nil
        let start = tail ?? boundary
        let kept: Int
        if tail != nil { kept = turns.count - 2 }
        else { kept = start == 0 ? 0 : turns.lastIndex(where: \.ended).map { $0 + 1 } ?? 0 }
        let items = state?.items ?? []
        let streaming = state?.turnID == nil ? nil : items.indices.last
        var visible: [ChatMessage] = []
        visible.reserveCapacity(items.count - start + outgoing.count)
        var hidden: [Int] = []
        for index in start..<items.count {
            var item = items[index]
            if item.role == .separator { boundary = index + 1 }
            if item.role == .assistant {
                item.text = TranscriptPresentation.assistantText(item.text, streaming: index == streaming)
                if questions.contains(item.id) || (item.text.isEmpty && item.assets.isEmpty) {
                    hidden.append(index)
                    continue
                }
            }
            visible.append(item)
        }
        for request in outgoing where request.chat == selected?.id { visible.append(request.message) }
        let suffix = TranscriptTurn.partition(visible, splittingAtRequests: true, reusing: Array(turns[kept...]))
        if kept == 0 { turns = suffix }
        else { turns.replaceSubrange(kept..., with: suffix) }
        displayedState = state
        displayedQuestions = questions
        state?.displayedThrough = boundary
        // An unfinished turn is partitioned from left to right. Leave two
        // runs editable, so changes to the last row (including a tool joining
        // its neighbor) cannot affect the previous split. Convert the visible
        // message count back to a raw index, including any omitted replies.
        state?.displayedTailStart = nil
        if outgoing.isEmpty, suffix.count >= 2, !suffix.suffix(2).contains(where: \.ended) {
            var offset = items.count
            for run in suffix.suffix(2) { offset -= run.messages.count }
            for index in hidden.reversed() {
                if index < offset { break }
                offset -= 1
            }
            state?.displayedTailStart = offset
        }
    }

    var models: [ModelChoice] = []
    var harness: Harness = .codex
    var model = ""
    var effort = ""
    var fastMode = false
    var draft = ""
    /// The open composer's subagents, once they differ from the defaults. Sending returns to the defaults.
    var chosenAgents: AgentPlan?
    var agentPlan: AgentPlan {
        get { chosenAgents ?? chatDefaults.agents }
        set { chosenAgents = newValue }
    }
    var agentRuns: [String: AgentRun] = [:]
    @ObservationIgnored var preparingAgents: AgentRun?
    @ObservationIgnored let agentHistory: AgentHistory
    var cwd = DesktopStore.defaultWorkspace.path {
        didSet {
            if cwd != oldValue, permission == ConfiguredPermissions.title {
                permission = "Ask for approval"
                selectedPermissions = nil
            }
        }
    }
    var selectedPermissions: ConfiguredPermissions?
    var planMode = false
    var attachments: [ComposerAttachment] = []
    var mentions: [ComposerPlugin] = []
    /// The open chat's messages waiting for its running turn to end.
    var queue: [QueuedMessage] = []
    var goal: ComposerGoal?
    /// The plugins and goal of a new chat's draft while it is on another harness than Codex.
    @ObservationIgnored var codexExtras: (mentions: [ComposerPlugin], goal: ComposerGoal?)?
    var permission = "Ask for approval"
    var busy = false
    var loading = false
    var notice: String?
    var approval: ApprovalPrompt?
    var draftProjectID: String?
    let statistics: StatisticsHistory
    let limitHistory: LimitHistory
    var usage: [Harness: AccountUsage] = [:]
    /// Sidebar lists whose first read hasn't finished. The sidebar draws skeleton rows in their place.
    var pendingLists: Set<SidebarList> = []
    /// Harnesses whose model catalog failed to load, so the composer stops showing it as loading.
    var catalogFailures: Set<Harness> = []
    /// The open chat's agents and sources. Its thread state is not observable, so `updateDisplay` mirrors them here.
    var activity = ConversationActivity()
    /// What the open chat's running turn is doing, mirrored like `activity`.
    var activeLabel = "Working"
    var liveOutputRate: Int?
    /// When the open chat's running turn started, mirrored like `activity`.
    var liveTurnStarted: Date?

    enum SidebarList: Hashable {
        case chats(Harness)
        case projects
    }

    static var defaultWorkspace: URL {
        let override = ProcessInfo.processInfo.environment["AZEL_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let home = override.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".azel")
        return home.appendingPathComponent("desktop/workspace", isDirectory: true)
    }

    var permissions: [String] { harness.permissionModes }
    /// Whether the composer can't name a model yet: the catalog, or the open chat's saved settings, are still loading.
    var modelPending: Bool {
        if models.isEmpty { return catalog[harness] == nil && !catalogFailures.contains(harness) }
        return loading && selected.flatMap { threadStates[$0.id]?.model.isEmpty } == true
    }
    var currentProject: DesktopProject? {
        let id = selected.map { $0.projectID } ?? draftProjectID
        return projects.first { $0.id == id }
    }

    var peers: [Harness: RuntimePeer] = [:]
    var connecting: [Harness: (peer: RuntimePeer, task: Task<RuntimePeer, Error>)] = [:]
    @ObservationIgnored private(set) var shuttingDown = false
    var catalog: [Harness: [ModelChoice]] = [:]
    /// The harness and settings a new chat starts with, from the desktop preferences.
    var chatDefaults = ChatDefaults()
    @ObservationIgnored var titleRequests: [String: CodexTitleRequest] = [:]
    @ObservationIgnored var sessionIndex: [String: DesktopSession] = [:]
    @ObservationIgnored var sessionReads: [Harness: SessionListRead] = [:]
    @ObservationIgnored var loadedCursors: [Harness: Set<String>] = [:]
    @ObservationIgnored var archiveRevision = 0
    var archivedAt: [String: Int] = [:]
    var nextPage: [Harness: String] = [:]
    var threadStates: [String: ThreadViewState] = [:]
    /// Chats whose turn finished while another chat was open. The sidebar marks them until they are opened.
    var unread: Set<String> = []
    var approvals: [ApprovalPrompt] = []
    var parentThreads: [String: String] = [:]
    @ObservationIgnored var pendingProjects: [String: String] = [:]
    @ObservationIgnored var loginID: String?
    @ObservationIgnored var loginStarting = false
    var selectionVersion = 0
    @ObservationIgnored var refreshVersion = 0
    @ObservationIgnored var projectListVersion = 0
    @ObservationIgnored var catalogLoads: [Harness: Int] = [:]
    @ObservationIgnored var usageLoads: [Harness: Int] = [:]
    @ObservationIgnored var usageReadAt: [Harness: Date] = [:]
    var sending = false
    /// A draft is on its way into the running turn or the queue.
    var submitting = false
    var startingTurn = false
    @ObservationIgnored var cancelStartingTurn = false
    @ObservationIgnored var turnStart: Task<Void, Never>?
    /// If a follow-up is already waiting on a failed start, prepend the
    /// original request only after the follow-up has returned to the draft.
    @ObservationIgnored var failedStartRecovery: (() -> Void)?
    /// A request on its way to a chat that has no thread state to hold it yet, as the transcript shows it,
    /// with the ID of the chat it was sent from, or nil for a new chat.
    @ObservationIgnored var outgoing: [(chat: String?, message: ChatMessage)] = []
    /// How many requests the composer has sent. The transcript brings each one into view.
    var sentCount = 0
    @ObservationIgnored var lastStreamRender: ContinuousClock.Instant?
    @ObservationIgnored var renderTask: Task<Void, Never>?
    @ObservationIgnored var paging: [Harness: Int] = [:]
    @ObservationIgnored var started = false
    let makePeer: (Harness) -> RuntimePeer
    /// The settings each chat's latest turn ran with, which reopening it after a relaunch restores.
    let turnSpeedHistory: TurnSpeedHistory
    let chatSettings: ChatSettingsStore

    init(makePeer: ((Harness) -> RuntimePeer)? = nil, chatSettings: ChatSettingsStore = ChatSettingsStore(),
         turnSpeedHistory: TurnSpeedHistory = TurnSpeedHistory(), statisticsFile: URL? = nil, limitsFile: URL? = nil,
         agentDirectory: URL? = nil) {
        agentHistory = AgentHistory(directory: agentDirectory)
        statistics = StatisticsHistory(file: statisticsFile)
        limitHistory = LimitHistory(file: limitsFile)
        self.makePeer = makePeer ?? { RuntimePeer.bundled($0) }
        self.chatSettings = chatSettings
        self.turnSpeedHistory = turnSpeedHistory
    }

    func start() {
        guard !started else { return }
        started = true
        Task { await statistics.prepare(store: self) }
        trackLimits()
        Task {
            if let error = await chatSettings.load(), notice == nil { notice = error }
        }
        pendingLists = Set(Harness.allCases.map(SidebarList.chats)).union([.projects])
        refresh()
    }

    func connect(_ harness: Harness) async throws -> RuntimePeer {
        guard !shuttingDown else { throw CancellationError() }
        if let peer = peers[harness] { return peer }
        if let connection = connecting[harness] { return try await connection.task.value }
        let peer = makePeer(harness)
        let task = Task { @MainActor [self, peer] in
            guard !shuttingDown else { throw CancellationError() }
            peer.onMessage = { [weak self, weak peer] message, time in
                guard let self, let peer else { return }
                await self.receiveFromRuntime(message, peer: peer, at: time)
            }
            peer.onExit = { [weak self, weak peer] reason in
                guard let self, let peer, self.peers[harness] === peer else { return }
                self.peers[harness] = nil
                self.usage[harness] = nil
                self.usageLoads[harness] = nil
                self.usageReadAt[harness] = nil
                if harness == .codex { self.loginID = nil }
                self.runtimeDisconnected(harness)
                self.notice = "\(harness.title): \(reason)"
            }
            do {
                try peer.launch()
                _ = try await peer.request("initialize", [
                    "clientInfo": ["name": "azel_desktop", "title": "Azel", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development"],
                    "capabilities": ["experimentalApi": true],
                ])
                try peer.write(["method": "initialized"])
                peers[harness] = peer
                return peer
            } catch {
                peer.shutdown()
                throw error
            }
        }
        connecting[harness] = (peer, task)
        defer { connecting[harness] = nil }
        return try await task.value
    }

    private func runtimeDisconnected(_ harness: Harness) {
        var changed = false
        let prefix = harness.rawValue + "/"
        for (id, state) in threadStates where id.hasPrefix(prefix) && agentRuns[id] == nil {
            // A read-only snapshot may belong to another Azel window.
            if state.resumed || state.turnID != nil, sessionIndex[id]?.active == true {
                sessionIndex[id]?.active = false
                changed = true
            }
            state.disconnect()
            if selected?.id != id { state.unloadHistory() }
        }
        parentThreads = parentThreads.filter { !$0.key.hasPrefix(prefix) }
        approvals.removeAll { prompt in
            prompt.harness == harness && !agentRuns.values.contains { prompt.id.hasPrefix($0.record.id.uuidString + "/") }
        }
        if changed { rebuildSessions() }
        if selected?.harness == harness || approval?.harness == harness { updateDisplay() }
    }

    func setHarness(_ source: Harness) {
        guard selected == nil, canChangeChat, harness != source else { return }
        moveDraft(to: source)
        useDefaults(of: source)
    }

    /// Changes the open draft's harness and keeps what was written. Only Codex has plugins and goals, so they are
    /// set aside until the draft returns to it.
    func moveDraft(to source: Harness) {
        guard harness != source else { return }
        if harness == .codex {
            codexExtras = (mentions, goal)
            mentions = []
            goal = nil
        } else if source == .codex, let extras = codexExtras {
            mentions = extras.mentions
            goal = extras.goal
            codexExtras = nil
        }
        harness = source
    }

    func applyCatalog() {
        guard let available = catalog[harness] else { models = []; return }
        models = available
        let preferred = models.first { $0.id == model } ?? models.first { $0.isDefault } ?? models.first
        model = preferred?.id ?? ""
        if preferred?.fastTier == nil { fastMode = false }
        if preferred?.efforts.contains(effort) != true { effort = preferred?.defaultEffort ?? "" }
    }

    func chooseModel(_ id: String) {
        guard let choice = models.first(where: { $0.id == id }) else { return }
        model = id
        if choice.fastTier == nil { fastMode = false }
        if !choice.efforts.contains(effort) { effort = choice.defaultEffort }
    }

    func projectEdit(_ method: String, _ params: JSONObject) {
        Task {
            do {
                let peer = try await connect(.claude)
                _ = try await peer.request(method, params)
                try await fetchProjects(peer)
            } catch { notice = error.localizedDescription }
        }
    }

    func saveProject(_ project: DesktopProject?, name: String, roots: [String], icon: String, color: String) async throws {
        let peer = try await connect(.claude)
        var fields: JSONObject = [:]
        if name != project?.name { fields["name"] = name }
        if roots != project?.roots { fields["roots"] = roots }
        if icon != (project?.icon ?? "folder") || project == nil { fields["icon"] = icon }
        if color != project.map({ $0.color.isEmpty ? "indigo" : $0.color }) { fields["color"] = color }
        if let project {
            guard !fields.isEmpty else { return }
            fields["projectId"] = project.id
        }
        _ = try await peer.request(project == nil ? "project/create" : "project/update", fields)
        // A refresh failure after a successful creation must not invite creating it twice.
        do { try await fetchProjects(peer) } catch { notice = error.localizedDescription }
    }

    func removeProject(_ project: DesktopProject) { projectEdit("project/delete", ["projectId": project.id]) }
    func assign(_ session: DesktopSession, to project: DesktopProject?) {
        projectEdit("project/assign", ["harness": session.harness.rawValue, "threadId": session.threadID, "projectId": project?.id as Any? ?? NSNull()])
    }

    func signInToCodex() {
        guard !loginStarting else { return }
        loginStarting = true
        Task {
            defer { loginStarting = false }
            do {
                let peer = try await connect(.codex)
                if let loginID {
                    _ = try await peer.request("account/login/cancel", ["loginId": loginID])
                    self.loginID = nil
                }
                let reply = try await peer.request("account/login/start", ["type": "chatgpt"])
                loginID = reply["loginId"] as? String
                guard let link = reply["authUrl"] as? String, let url = URL(string: link),
                      url.scheme == "https", NSWorkspace.shared.open(url) else {
                    throw DesktopError("Could not open the Codex sign-in page.")
                }
            } catch { notice = error.localizedDescription }
        }
    }

    func shutdown() {
        // A peer waiting for initialize has a live pipe but isn't in peers
        // yet. Close it now, and prevent deferred refreshes from reopening it.
        shuttingDown = true
        preparingAgents?.close()
        for run in Array(agentRuns.values) { run.close() }
        for request in titleRequests.values { request.cancel() }
        for connection in connecting.values { connection.peer.shutdown() }
        connecting.removeAll()
        for peer in peers.values { peer.shutdown() }
        peers.removeAll()
        agentHistory.flush()
        limitHistory.flush()
        turnSpeedHistory.finishSaves()
    }
}
