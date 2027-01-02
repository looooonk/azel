import Foundation

/// Matches the runtime's copy of a sent prompt to the one already on screen, so its row keeps its identity.
/// An echo can arrive after another steer has already been sent.
struct PromptEchoes {
    private var pending: [String] = []
    /// The displayed ID of each echoed prompt, by the ID the runtime gave it.
    private var shown: [String: String] = [:]

    mutating func expect(_ id: String) { pending.append(id) }

    /// Returns whether the prompt was still waiting for its echo.
    mutating func stopExpecting(_ id: String) -> Bool {
        guard pending.contains(id) else { return false }
        pending.removeAll { $0 == id }
        return true
    }

    /// The ID to show `item` under. The first echo of a pending prompt settles it.
    mutating func displayID(for item: ChatMessage, among items: [ChatMessage]) -> String {
        if let id = shown[item.id] { return id }
        guard item.role == .user, !pending.isEmpty else { return item.id }
        // Older runtimes may omit clientId. Match the oldest identical pending request
        // only for a new item, so replaying an earlier message cannot consume a steer.
        var match = item.clientID ?? item.id
        if item.clientID == nil, !pending.contains(match), !items.contains(where: { $0.id == item.id }),
           let oldest = items.first(where: { pending.contains($0.id) && $0.text == item.text
               && $0.assets.map(\.bytes) == item.assets.map(\.bytes)
               && $0.assets.filter { $0.bytes == nil } == item.assets.filter { $0.bytes == nil } }) {
            match = oldest.id
        }
        guard stopExpecting(match) else { return item.id }
        shown[item.id] = match
        return match
    }
}
