import Foundation

/// A conversation as the runtime saved it, read into the messages and activity the transcript shows.
struct ThreadHistory {
    private(set) var items: [ChatMessage] = []
    private(set) var activity = ConversationActivity()
    /// The turn that was still running when the history was read.
    private(set) var runningTurn: (id: String, startedAt: Date?)?

    /// Reads the thread of a `thread/read` or `thread/resume` result.
    init(_ raw: JSONObject, speeds: [String: TurnSpeedRecord] = [:]) {
        append(raw["turns"] as? [JSONObject] ?? [], cwd: raw["cwd"] as? String, speeds: speeds)
    }

    fileprivate mutating func append(_ page: [JSONObject], cwd: String?, speeds: [String: TurnSpeedRecord]) {
        // Bridging items from Foundation took most of the time to read a long history, so each turn's are bridged once.
        let turns = page.map { turn in (turn: turn, items: turn["items"] as? [JSONObject] ?? []) }
        let priorAgents = activity.agents
        for turn in turns {
            for item in turn.items { activity.record(item, cwd: cwd) }
        }
        if activity.agents != priorAgents {
            // A later page may contain the first name for an earlier agent.
            for index in items.indices where !items[index].agents.isEmpty {
                items[index].agents = activity.named(items[index].agents)
            }
        }
        for turn in turns {
            let start = (turn.turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            let status = turn.turn["status"] as? String
            let entries = turn.items.compactMap(ChatMessage.fromItem).map { parsed in
                var item = parsed
                item.agents = activity.named(item.agents)
                if item.toolStatus == "inProgress", status != "inProgress" {
                    item.toolStatus = status == "completed" ? "finished" : "interrupted"
                }
                if item.role == .user && item.sentAt == nil { item.sentAt = start }
                return item
            }
            let record = (turn.turn["id"] as? String).flatMap { speeds[$0] }
            let matched = record.flatMap { $0.matches(turn.turn, messages: entries[...]) ? $0 : nil }
            items.append(contentsOf: entries)
            items.append(contentsOf: ChatMessage.turnEnding(turn.turn, speed: matched?.speed, savedDuration: matched?.durationMs))
        }
        if let latest = turns.last?.turn {
            if latest["status"] as? String == "inProgress", let id = latest["id"] as? String {
                runningTurn = (id, (latest["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
            } else {
                runningTurn = nil
            }
        }
    }

    /// Reads `raw` off the main thread. A history of thousands of items took tens of milliseconds to read.
    static func read(_ raw: JSONObject, speeds: [String: TurnSpeedRecord] = [:]) async -> Self {
        await Task.detached(priority: .userInitiated) { Self(raw, speeds: speeds) }.value
    }
}

/// Only fall back to pages for Codex histories that exceeded the packet limit.
/// Legacy rollouts may need a full server-side replay for each page.
struct ThreadSnapshot {
    let threadID: String
    let reply: JSONObject
    let thread: JSONObject
    let paged: Bool

    func history(peer: RuntimePeer, speeds: [String: TurnSpeedRecord] = [:],
                 current: @MainActor () -> Bool = { true }) async throws -> ThreadHistory {
        guard paged else { return await ThreadHistory.read(thread, speeds: speeds) }
        var history = ThreadHistory([:])
        var previous: Set<String> = []
        var cursor: String?
        var limit = 32
        while true {
            guard !Task.isCancelled, await current() else { throw CancellationError() }
            var params: JSONObject = ["threadId": threadID, "limit": limit, "sortDirection": "asc", "itemsView": "full"]
            params["cursor"] = cursor
            let page: JSONObject
            do { page = try await peer.request("thread/turns/list", params) }
            catch is RuntimePacketLimit where limit > 1 {
                limit /= 2
                continue
            }
            guard !Task.isCancelled, await current() else { throw CancellationError() }
            guard let turns = page["data"] as? [JSONObject] else { throw DesktopError("The history page is missing.") }
            // Release this page's protocol objects before requesting the next.
            history.append(turns, cwd: thread["cwd"] as? String, speeds: speeds)
            guard let next = page["nextCursor"] as? String, !next.isEmpty else { return history }
            guard previous.insert(next).inserted else { throw DesktopError("The runtime repeated a history page.") }
            cursor = next
        }
    }
}

extension RuntimePeer {
    func readThread(_ params: JSONObject, pages: Bool = false) async throws -> ThreadSnapshot {
        guard let id = params["threadId"] as? String else { throw DesktopError("A conversation ID is required.") }
        var request = params
        var paged = pages && harness == .codex
        request["includeTurns"] = !paged
        let reply: JSONObject
        do { reply = try await self.request("thread/read", request) }
        catch is RuntimePacketLimit where harness == .codex && !paged {
            paged = true
            request["includeTurns"] = false
            reply = try await self.request("thread/read", request)
        }
        guard let thread = reply["thread"] as? JSONObject else { throw DesktopError("The conversation history is unavailable.") }
        return ThreadSnapshot(threadID: id, reply: reply, thread: thread, paged: paged)
    }
}
