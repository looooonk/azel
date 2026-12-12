import Foundation

@MainActor
extension DesktopStore {
    /// Deliver independent results as the indexes respond. Keep membership
    /// scoped to each harness, including chats beyond the loaded recent pages.
    func searchSessions(_ query: String, archived: Bool, receive: ([DesktopSession]) -> Void) async {
        guard archived || !query.isEmpty else { return }
        await withTaskGroup(of: [DesktopSession].self) { group in
            for source in Harness.allCases {
                group.addTask { await self.matches(query, source: source, archived: archived) }
            }
            for await results in group {
                guard !Task.isCancelled else { return }
                if !results.isEmpty { receive(results) }
            }
        }
    }

    private func matches(_ query: String, source: Harness, archived: Bool) async -> [DesktopSession] {
        do {
            try Task.checkCancellation()
            let peer = try await connect(source)
            var params: JSONObject = ["searchTerm": query, "limit": 100, "sortKey": "recency_at"]
            if archived { params["archived"] = true }
            let result = try await peer.request("thread/list", params)
            try Task.checkCancellation()
            var seen = Set<String>()
            return (result["data"] as? [JSONObject] ?? []).compactMap {
                guard var session = DesktopSession($0, harness: source),
                      seen.insert(session.id).inserted else { return nil }
                session.projectID = projects.first { $0.members.contains(session.id) }?.id
                return session
            }
        } catch { return [] }
    }
}
