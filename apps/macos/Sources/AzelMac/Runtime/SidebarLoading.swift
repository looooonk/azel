import Foundation

@MainActor
extension DesktopStore {
    func refresh() {
        refreshVersion += 1
        projectListVersion += 1
        let version = refreshVersion
        catalogFailures = []
        for source in Harness.allCases {
            Task {
                guard version == refreshVersion else { return }
                let peer: RuntimePeer
                do { peer = try await connect(source) }
                catch {
                    guard version == refreshVersion else { return }
                    pendingLists.remove(.chats(source))
                    if source == .claude { pendingLists.remove(.projects) }
                    if catalog[source] == nil { catalogFailures.insert(source) }
                    showRefreshError(error, from: source)
                    return
                }
                guard version == refreshVersion else { return }

                // The lists, catalog and usage can fail independently. Send the
                // selected catalog first even when the server processes calls serially.
                Task { await refreshList(.chats(source), from: peer, version: version) }
                if source == .claude {
                    Task { await refreshList(.projects, from: peer, version: version) }
                }
                Task { await fetchUsage(peer, version: version) }
                if source == harness { await loadCatalog(peer, version: version) }
            }
        }
    }

    private func showRefreshError(_ error: Error, from source: Harness) {
        // Antigravity is optional. Report its errors only while it is selected.
        guard source != .antigravity || harness == source else { return }
        notice = "\(source.title): \(error.localizedDescription)"
    }

    private func refreshList(_ list: SidebarList, from peer: RuntimePeer, version: Int) async {
        guard version == refreshVersion else { return }
        do {
            switch list {
            case .chats: try await fetchSessions(peer, after: nil, version: version)
            case .projects: try await fetchProjects(peer)
            }
        } catch {
            guard version == refreshVersion else { return }
            pendingLists.remove(list)
            showRefreshError(error, from: peer.harness)
        }
    }

    func loadCatalogIfNeeded(_ source: Harness) {
        // Before the store starts, its first refresh reads the open harness's catalog.
        guard started, catalog[source] == nil, catalogLoads[source] != refreshVersion else { return }
        catalogFailures.remove(source)
        let version = refreshVersion
        Task {
            do {
                let peer = try await connect(source)
                guard version == refreshVersion, catalog[source] == nil else { return }
                await loadCatalog(peer, version: version)
            } catch {
                guard version == refreshVersion, catalog[source] == nil else { return }
                catalogFailures.insert(source)
                if harness == source { showRefreshError(error, from: source) }
            }
        }
    }

    private func loadCatalog(_ peer: RuntimePeer, version: Int) async {
        let source = peer.harness
        guard catalogLoads[source] != version else { return }
        catalogLoads[source] = version
        defer { if catalogLoads[source] == version { catalogLoads[source] = nil } }
        do { try await fetchModels(peer, version: version) }
        catch {
            guard version == refreshVersion else { return }
            if catalog[source] == nil { catalogFailures.insert(source) }
            if harness == source { showRefreshError(error, from: source) }
        }
    }

    func fetchModels(_ peer: RuntimePeer, version: Int) async throws {
        let result = try await peer.request("model/list", ["limit": 100])
        guard version == refreshVersion else { return }
        catalogFailures.remove(peer.harness)
        let choices = (result["data"] as? [JSONObject] ?? []).compactMap(ModelChoice.init)
        catalog[peer.harness] = choices.filter { peer.harness != .claude || $0.id != "default" }.sorted(by: ModelChoice.pickerOrder)
        if harness == peer.harness { applyCatalog() }
    }

    func fetchProjects(_ peer: RuntimePeer) async throws {
        projectListVersion += 1
        let version = projectListVersion
        let reply: JSONObject
        do { reply = try await peer.request("project/list") }
        catch {
            guard version == projectListVersion else { return }
            throw error
        }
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
        if let cursor, nextPage[peer.harness] != cursor { return }
        if cursor == nil {
            sessionIndex = sessionIndex.filter { id, session in
                session.harness != peer.harness || selected?.id == id || threadStates[id]?.turnID != nil
            }
        }
        let next = reply["nextCursor"] as? String
        // A server returning the same cursor cannot advance this page.
        nextPage[peer.harness] = next == cursor || next?.isEmpty == true ? nil : next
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
    }

    func hasMore(from filter: Harness?) -> Bool {
        guard let filter else { return !nextPage.isEmpty }
        return nextPage[filter] != nil
    }

    func loadMore(from filter: Harness?) {
        let version = refreshVersion
        for (source, cursor) in nextPage where paging[source] != version && (filter == nil || filter == source) {
            paging[source] = version
            Task {
                defer { if paging[source] == version { paging[source] = nil } }
                do {
                    let peer = try await connect(source)
                    guard version == refreshVersion, nextPage[source] == cursor else { return }
                    try await fetchSessions(peer, after: cursor, version: version)
                } catch {
                    if version == refreshVersion { showRefreshError(error, from: source) }
                }
            }
        }
    }
}
