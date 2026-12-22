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
        var models: [JSONObject] = []
        var cursors: Set<String> = []
        var params: JSONObject = ["limit": 100]
        while version == refreshVersion {
            let page = try await peer.request("model/list", params)
            models += page["data"] as? [JSONObject] ?? []
            guard let next = page["nextCursor"] as? String, !next.isEmpty, cursors.insert(next).inserted else { break }
            params["cursor"] = next
        }
        guard version == refreshVersion else { return }
        let choices = await Task.detached(priority: .userInitiated) { [models] in
            var seen = Set<String>()
            return models.compactMap { data -> ModelChoice? in
                guard let item = ModelChoice(data), !item.id.isEmpty, item.id != "default", item.id != "recommended",
                      seen.insert(item.id).inserted else { return nil }
                return item
            }.sorted(by: ModelChoice.pickerOrder)
        }.value
        // The saved model may be on the last page. Applying any earlier
        // page on its own would replace that choice with a default.
        guard version == refreshVersion, !peer.closed else { return }
        catalogFailures.remove(peer.harness)
        catalog[peer.harness] = choices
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
        let source = peer.harness
        // A new first page supersedes an older read. Never let a stale
        // pagination request supersede a refresh.
        guard version == refreshVersion, cursor == nil || sessionReads[source] == nil else { return }
        let atStart = archiveRevision
        let read = SessionListRead()
        sessionReads[source] = read
        defer { if sessionReads[source] === read { sessionReads[source] = nil } }
        var params: JSONObject = ["limit": 80, "sortKey": "recency_at"]
        if let cursor { params["cursor"] = cursor }
        let reply: JSONObject
        do { reply = try await peer.request("thread/list", params) }
        catch {
            guard sessionReads[source] === read else { return }
            throw error
        }
        guard version == refreshVersion, sessionReads[source] === read else { return }
        if let cursor {
            guard nextPage[source] == cursor else { return }
            loadedCursors[source, default: []].insert(cursor)
        } else {
            loadedCursors[source] = nil
            sessionIndex = sessionIndex.filter { id, session in
                session.harness != source || selected?.id == id || threadStates[id]?.turnID != nil || read.changes[id] != nil
            }
        }
        if let next = reply["nextCursor"] as? String, !next.isEmpty, loadedCursors[source]?.contains(next) != true {
            nextPage[source] = next
        } else {
            nextPage[source] = nil
        }
        let listed = (reply["data"] as? [JSONObject] ?? []).compactMap { DesktopSession($0, harness: source) }
        mergeListedSessions(listed, requestedAt: atStart)
        for (id, change) in read.changes {
            if let name = change.title { sessionIndex[id]?.title = name }
            if let active = change.active { sessionIndex[id]?.active = active }
            if let date = change.updatedAt { sessionIndex[id]?.updatedAt = date }
        }
        rebuildSessions()
        if cursor == nil { pendingLists.remove(.chats(peer.harness)) }
    }

    func mergeListedSessions(_ sessions: [DesktopSession], requestedAt revision: Int) {
        for var session in sessions {
            if let archived = archivedAt[session.id], archived > revision { continue }
            // A newer list can report a chat restored in another window.
            archivedAt[session.id] = nil
            if threadStates[session.id]?.turnID != nil { session.active = true }
            sessionIndex[session.id] = session
        }
    }

    func rebuildSessions() {
        var memberships: [String: String] = [:]
        for project in projects {
            for member in project.members { memberships[member] = project.id }
        }
        for id in sessionIndex.keys {
            let project = pendingProjects[id] ?? memberships[id]
            if sessionIndex[id]?.projectID != project { sessionIndex[id]?.projectID = project }
        }
        sessions = sessionIndex.values.filter { !agentHistory.children.contains($0.id) }.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        if let id = selected?.id, let current = sessionIndex[id] { selected = current }
    }

    /// A title or turn event affects just one already listed chat. Most are
    /// status changes at the top of the list and need no move at all.
    func updateListedSession(_ id: String) {
        guard let updated = sessionIndex[id] else { return }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            rebuildSessions()
            return
        }
        if selected?.id == id { selected = updated }
        guard sessions[index] != updated else { return }
        if sessions[index].updatedAt == updated.updatedAt {
            sessions[index] = updated
            return
        }
        sessions.remove(at: index)
        let destination = sessions.firstIndex {
            ($0.updatedAt, $0.id) < (updated.updatedAt, updated.id)
        } ?? sessions.count
        sessions.insert(updated, at: destination)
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

/// Track just the fields changed by notifications during a list read. Other
/// fields (e.g. cwd and preview) can still come from that response.
@MainActor
final class SessionListRead {
    struct Change {
        var title: String?
        var active: Bool?
        var updatedAt: Date?
    }

    var changes: [String: Change] = [:]

    func created(_ session: DesktopSession) {
        changes[session.id] = Change(title: session.title, active: session.active, updatedAt: session.updatedAt)
    }
}
