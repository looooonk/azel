import AppKit
import Combine
import Foundation

@MainActor
final class DesktopStore: ObservableObject {
    @Published var sessions: [DesktopSession] = []
    @Published var projects: [DesktopProject] = []
    @Published var selected: DesktopSession?
    @Published var messages: [ChatMessage] = []
    @Published var models: [ModelChoice] = []
    @Published var harness: Harness = .codex
    @Published var model = ""
    @Published var effort = ""
    @Published var fastMode = false
    @Published var draft = ""
    @Published var cwd = DesktopStore.defaultWorkspace.path {
        didSet {
            if cwd != oldValue, permission == ConfiguredPermissions.title {
                permission = "Ask for approval"
                selectedPermissions = nil
            }
        }
    }
    var selectedPermissions: ConfiguredPermissions?
    @Published var planMode = false
    @Published var images: [ComposerImage] = []
    @Published var mentions: [ComposerPlugin] = []
    /// The open chat's messages waiting for its running turn to end.
    @Published var queue: [QueuedMessage] = []
    @Published var goal: ComposerGoal?
    @Published var permission = "Ask for approval"
    @Published var busy = false
    @Published var loading = false
    @Published var hasMore = false
    @Published var notice: String?
    @Published var approval: ApprovalPrompt?
    @Published var draftProjectID: String?
    @Published var usage: [Harness: AccountUsage] = [:]
    /// Sidebar lists whose first read hasn't finished. The sidebar draws skeleton rows in their place.
    @Published var pendingLists: Set<SidebarList> = []
    /// Harnesses whose model catalog failed to load, so the composer stops showing it as loading.
    @Published var catalogFailures: Set<Harness> = []

    enum SidebarList: Hashable {
        case chats(Harness)
        case projects
    }

    static var defaultWorkspace: URL {
        let override = ProcessInfo.processInfo.environment["AZEL_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let home = override.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".azel")
        return home.appendingPathComponent("desktop/workspace", isDirectory: true)
    }

    var permissions: [String] {
        harness == .codex ? ["Read only", "Ask for approval", "Approve for me", "Full Access"] : ["Ask for approval", "Accept edits", "Approve for me", "Full Access"]
    }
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
    var connecting: [Harness: Task<RuntimePeer, Error>] = [:]
    var catalog: [Harness: [ModelChoice]] = [:]
    var sessionIndex: [String: DesktopSession] = [:]
    var archiveRevision = 0
    var archivedAt: [String: Int] = [:]
    var nextPage: [Harness: String] = [:]
    var threadStates: [String: ThreadViewState] = [:]
    var approvals: [ApprovalPrompt] = []
    var parentThreads: [String: String] = [:]
    var pendingProjects: [String: String] = [:]
    var loginID: String?
    var loginStarting = false
    var selectionVersion = 0
    var refreshVersion = 0
    private var projectListVersion = 0
    var usageReadAt: [Harness: Date] = [:]
    var sending = false
    /// A draft is on its way into the running turn or the queue.
    var submitting = false
    var startingTurn = false
    var cancelStartingTurn = false
    var turnStart: Task<Void, Never>?
    var renderTask: Task<Void, Never>?
    var paging = false
    var started = false
    let makePeer: (Harness) -> RuntimePeer

    init(makePeer: ((Harness) -> RuntimePeer)? = nil) {
        self.makePeer = makePeer ?? { RuntimePeer.bundled($0) }
    }

    func start() {
        guard !started else { return }
        started = true
        pendingLists = Set(Harness.allCases.map(SidebarList.chats)).union([.projects])
        refresh()
    }

    func connect(_ harness: Harness) async throws -> RuntimePeer {
        if let peer = peers[harness] { return peer }
        if let task = connecting[harness] { return try await task.value }
        let peer = makePeer(harness)
        let task = Task { @MainActor [self, peer] in
            peer.onMessage = { [weak self] message in self?.receive(message, from: harness) }
            peer.onExit = { [weak self, weak peer] reason in
                guard let self, let peer, self.peers[harness] === peer else { return }
                self.peers[harness] = nil
                self.usage[harness] = nil
                if harness == .codex { self.loginID = nil }
                for (id, state) in self.threadStates where id.hasPrefix(harness.rawValue + "/") {
                    state.turnID = nil
                    state.resumed = false
                }
                self.approvals.removeAll { $0.harness == harness }
                self.updateDisplay()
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
        connecting[harness] = task
        defer { connecting[harness] = nil }
        return try await task.value
    }

    func refresh() {
        refreshVersion += 1
        let version = refreshVersion
        catalogFailures = []
        for source in Harness.allCases {
            Task {
                do {
                    let peer = try await connect(source)
                    async let limits: Void = fetchUsage(peer, version: version)
                    async let threads: Void = fetchSessions(peer, after: nil, version: version)
                    if source == .claude { try await fetchProjects(peer) }
                    if source == harness { try await fetchModels(peer, version: version) }
                    try await threads
                    await limits
                } catch {
                    pendingLists.remove(.chats(source))
                    if source == .claude { pendingLists.remove(.projects) }
                    if catalog[source] == nil { catalogFailures.insert(source) }
                    if version == refreshVersion { notice = "\(source.title): \(error.localizedDescription)" }
                }
            }
        }
    }

    func fetchModels(_ peer: RuntimePeer, version: Int) async throws {
        let result = try await peer.request("model/list", ["limit": 100])
        guard version == refreshVersion else { return }
        let choices = (result["data"] as? [JSONObject] ?? []).compactMap(ModelChoice.init)
        catalog[peer.harness] = choices.filter { peer.harness != .claude || $0.id != "default" }.sorted(by: ModelChoice.pickerOrder)
        if harness == peer.harness { applyCatalog() }
    }

    func fetchProjects(_ peer: RuntimePeer) async throws {
        projectListVersion += 1
        let version = projectListVersion
        let reply = try await peer.request("project/list")
        guard version == projectListVersion else { return }
        projects = (reply["data"] as? [JSONObject] ?? []).compactMap(DesktopProject.init)
        rebuildSessions()
        pendingLists.remove(.projects)
    }

    func fetchSessions(_ peer: RuntimePeer, after cursor: String?, version: Int) async throws {
        let atStart = archiveRevision
        var params: JSONObject = ["limit": 80, "sortKey": "recency_at"]
        if let cursor { params["cursor"] = cursor }
        let reply = try await peer.request("thread/list", params)
        guard version == refreshVersion else { return }
        if cursor == nil {
            sessionIndex = sessionIndex.filter { id, session in
                session.harness != peer.harness || selected?.id == id || threadStates[id]?.turnID != nil
            }
        }
        nextPage[peer.harness] = reply["nextCursor"] as? String
        let listed = (reply["data"] as? [JSONObject] ?? []).compactMap { DesktopSession($0, harness: peer.harness) }
        mergeListedSessions(listed, requestedAt: atStart)
        rebuildSessions()
        if cursor == nil { pendingLists.remove(.chats(peer.harness)) }
    }

    func mergeListedSessions(_ sessions: [DesktopSession], requestedAt revision: Int) {
        for session in sessions {
            if let archived = archivedAt[session.id], archived > revision { continue }
            // A newer list can report a chat restored in another window.
            archivedAt[session.id] = nil
            sessionIndex[session.id] = session
        }
    }

    func rebuildSessions() {
        var memberships: [String: String] = [:]
        for project in projects {
            for member in project.members { memberships[member] = project.id }
        }
        for id in sessionIndex.keys { sessionIndex[id]?.projectID = pendingProjects[id] ?? memberships[id] }
        sessions = sessionIndex.values.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        if let id = selected?.id, let current = sessionIndex[id] { selected = current }
        hasMore = !nextPage.isEmpty
    }

    func loadMore() {
        guard !paging else { return }
        paging = true
        let version = refreshVersion
        let pages = nextPage
        Task {
            defer { paging = false }
            for (source, cursor) in pages {
                do { try await fetchSessions(connect(source), after: cursor, version: version) }
                catch { notice = error.localizedDescription }
            }
        }
    }

    func setHarness(_ source: Harness) {
        guard selected == nil, !sending, harness != source else { return }
        harness = source
        selectedPermissions = nil
        mentions = []
        goal = nil
        planMode = false
        permission = "Ask for approval"
        model = ""
        effort = ""
        fastMode = false
        applyCatalog()
        loadCatalogIfNeeded(source)
    }

    func loadCatalogIfNeeded(_ source: Harness) {
        guard catalog[source] == nil else { return }
        catalogFailures.remove(source)
        Task {
            do { try await fetchModels(connect(source), version: refreshVersion) }
            catch {
                if catalog[source] == nil { catalogFailures.insert(source) }
                if harness == source { notice = error.localizedDescription }
            }
        }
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
        for peer in peers.values { peer.shutdown() }
        peers.removeAll()
    }
}
