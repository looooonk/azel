import Foundation

struct SidebarOptions: Codable, Equatable {
    enum Grouping: String, CaseIterable, Codable {
        case project = "By project"
        case connection = "By connection"
        case list = "In one list"
    }
    enum Sort: String, CaseIterable, Codable {
        case updated = "Last updated"
        case manual = "Manual order"
    }
    var grouping = Grouping.project
    var sort = Sort.updated
    var sections: [String] = []
    var assignment: [String: String] = [:]
    var manualOrder: [String] = []
    var priority = false

    func ordered(_ chats: [DesktopSession]) -> [DesktopSession] {
        guard sort == .manual else { return chats }
        let positions = Dictionary(uniqueKeysWithValues: manualOrder.enumerated().map { ($0.element, $0.offset) })
        return chats.sorted { (positions[$0.id] ?? .max) < (positions[$1.id] ?? .max) }
    }

    enum Placement { case before, after }

    mutating func move(_ chat: String, relativeTo target: String, placement: Placement, among chats: [DesktopSession]) {
        guard chat != target, chats.contains(where: { $0.id == chat }), chats.contains(where: { $0.id == target }) else { return }
        let visible = ordered(chats).map(\.id)
        let visibleIDs = Set(visible)
        var result = visible.filter { $0 != chat }
        if let index = result.firstIndex(of: target) { result.insert(chat, at: placement == .before ? index : index + 1) }
        manualOrder = result + manualOrder.filter { !visibleIDs.contains($0) }
        sort = .manual
    }
}

@MainActor
extension DesktopStore {
    func markArchived(_ member: String) {
        guard archivedAt[member] == nil else { return }
        archiveRevision += 1
        archivedAt[member] = archiveRevision
        sessionIndex[member] = nil
        unread.remove(member)
        if selected?.id == member { newChat() }
        rebuildSessions()
    }

    func canArchive(_ member: String) -> Bool {
        let state = threadStates[member]
        return !(selected?.id == member && (sending || startingTurn || goal?.status == "active"))
            && sessionIndex[member]?.active != true && state?.turnID == nil && state?.goal?.status != "active"
    }

    func archive(_ members: Set<String>) {
        Task {
            var failures: [String] = []
            for member in members.sorted() {
                let parts = member.split(separator: "/", maxSplits: 1)
                guard archivedAt[member] == nil, parts.count == 2, let source = Harness(rawValue: String(parts[0])) else { continue }
                if !canArchive(member) {
                    failures.append("\(sessionIndex[member]?.title ?? "Chat") is still running.")
                    continue
                }
                do {
                    let peer = try await connect(source)
                    guard canArchive(member) else { throw DesktopError("The chat is still running.") }
                    _ = try await peer.request("thread/archive", ["threadId": String(parts[1])])
                    markArchived(member)
                } catch {
                    failures.append("Couldn’t archive \(sessionIndex[member]?.title ?? "chat"). \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { notice = failures.joined(separator: "\n") }
        }
    }
}
