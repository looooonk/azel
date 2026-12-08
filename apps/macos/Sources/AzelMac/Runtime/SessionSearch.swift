import Foundation

@MainActor
extension DesktopStore {
    /// Query each harness's index. Matches beyond the loaded recent pages retain
    /// the same source-scoped project membership as entries in the sidebar.
    func searchSessions(_ query: String) async -> [DesktopSession] {
        guard !query.isEmpty else { return [] }
        async let codex = matches(query, source: .codex)
        async let claude = matches(query, source: .claude)
        async let antigravity = matches(query, source: .antigravity)
        return await (codex + claude + antigravity).sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    private func matches(_ query: String, source: Harness) async -> [DesktopSession] {
        do {
            let peer = try await connect(source)
            let result = try await peer.request("thread/list", ["searchTerm": query, "limit": 100, "sortKey": "recency_at"])
            return (result["data"] as? [JSONObject] ?? []).compactMap {
                guard var session = DesktopSession($0, harness: source) else { return nil }
                session.projectID = projects.first { $0.members.contains(session.id) }?.id
                return session
            }
        } catch { return [] }
    }
}
