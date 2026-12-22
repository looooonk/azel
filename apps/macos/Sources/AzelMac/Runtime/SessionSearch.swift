import Foundation

/// Each provider has its own cursor. A result can move to an earlier page
/// while the user is searching, so deduplicate across the whole query.
struct SessionPages {
    fileprivate var next: [Harness: String] = [:]
    private var cursors: [Harness: Set<String>] = [:]
    private var shown: Set<String> = []
    var hasMore: Bool { !next.isEmpty }

    fileprivate mutating func append(_ page: SessionPage) -> [DesktopSession] {
        let source = page.source
        if let cursor = page.next, !cursor.isEmpty, cursors[source, default: []].insert(cursor).inserted {
            next[source] = cursor
        } else {
            next[source] = nil
        }
        return page.results.filter { shown.insert($0.id).inserted }
    }
}

private struct SessionPage {
    let source: Harness
    var results: [DesktopSession] = []
    var next: String?
}

@MainActor
extension DesktopStore {
    /// Deliver independent results as the indexes respond. A request for
    /// more never restarts providers that already returned their last page.
    @discardableResult
    func searchSessions(_ query: String, archived: Bool, after previous: SessionPages? = nil,
                        receive: ([DesktopSession]) -> Void) async -> SessionPages {
        var pages = previous ?? SessionPages()
        guard archived || !query.isEmpty else { return pages }
        await withTaskGroup(of: SessionPage.self) { group in
            for source in Harness.allCases {
                let cursor = previous?.next[source]
                if previous != nil && cursor == nil { continue }
                group.addTask { await self.matches(query, source: source, archived: archived, cursor: cursor) }
            }
            for await page in group {
                guard !Task.isCancelled else { return }
                let results = pages.append(page).filter { !agentHistory.children.contains($0.id) }
                if !results.isEmpty { receive(results) }
            }
        }
        return pages
    }

    private func matches(_ query: String, source: Harness, archived: Bool, cursor: String?) async -> SessionPage {
        do {
            try Task.checkCancellation()
            let peer = try await connect(source)
            var params: JSONObject = ["searchTerm": query, "limit": 100, "sortKey": "recency_at"]
            if archived { params["archived"] = true }
            if let cursor { params["cursor"] = cursor }
            let result = try await peer.request("thread/list", params)
            try Task.checkCancellation()
            let sessions = (result["data"] as? [JSONObject] ?? []).compactMap { data -> DesktopSession? in
                guard var session = DesktopSession(data, harness: source) else { return nil }
                session.projectID = projects.first { $0.members.contains(session.id) }?.id
                return session
            }
            return SessionPage(source: source, results: sessions, next: result["nextCursor"] as? String)
        } catch { return SessionPage(source: source) }
    }
}
