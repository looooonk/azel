import Foundation

/// A single child invocation. Only the parent inspection tool receives the
/// random ID. The provider's request ID can be reused after a reconnect.
struct AgentApproval {
    let id = UUID()
    let slot: String
    let connection: ObjectIdentifier
    let turn: String
    let attempt: Int
    let details: JSONObject
}

extension AgentRun {
    var reviewsEnabled: Bool {
        choices.permission == "Full Access" && choices.configured == nil && !choices.planMode
    }

    func review(for role: String, peer: RuntimePeer, method: String, params: JSONObject) -> AgentApproval? {
        guard reviewsEnabled, !reviewSlots.contains(role), peers[role] === peer,
              let slot = record.slots.first(where: { $0.id == role }), slot.status == .running,
              slot.harness == peer.harness, let thread = slot.thread, params["threadId"] as? String == thread,
              let turn = turns[role], params["turnId"] as? String == turn,
              method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval",
              params["kind"] == nil || params["kind"] as? String == "command" else { return nil }

        // Broader grants and managed network checkpoints stay with the user.
        for key in ["grantRoot", "additionalPermissions", "networkApprovalContext", "permissions"] {
            if let value = params[key], !(value is NSNull) { return nil }
        }
        let tool: JSONObject
        if peer.harness.bridged {
            // A bridge's human-readable path or title may omit most of the input.
            guard let exact = params["azelTool"] as? JSONObject,
                  let name = exact["name"] as? String, !name.isEmpty,
                  exact["input"] is JSONObject else { return nil }
            tool = exact
        } else {
            guard method == "item/commandExecution/requestApproval",
                  let command = params["command"] as? String, !command.isEmpty else { return nil }
            tool = ["name": "command", "input": ["command": command]]
        }
        var details: JSONObject = ["tool": tool, "cwd": params["cwd"] as? String ?? directory]
        details["reason"] = params["reason"] as? String
        details["environmentId"] = params["environmentId"] as? String
        // Never approve a truncated invocation. Large reviews remain on the Mac.
        guard let data = try? JSONSerialization.data(withJSONObject: details), data.count <= 8192 else { return nil }
        return AgentApproval(slot: role, connection: ObjectIdentifier(peer), turn: turn, attempt: slot.attempt, details: details)
    }

    /// All decisions, including a click in the app, consume the same pending
    /// prompt synchronously on the main actor. No selection change is needed.
    func handleReview(_ slot: AgentSlot, answer: Bool, args: JSONObject) throws -> JSONObject {
        let prefix = "\(record.id)/\(slot.id)/"
        guard reviewsEnabled, slot.status == .running, !reviewSlots.contains(slot.id),
              let store, let peer = peers[slot.id], !peer.closed,
              let index = store.approvals.firstIndex(where: { $0.id.hasPrefix(prefix) && $0.review != nil }),
              let review = store.approvals[index].review,
              review.connection == ObjectIdentifier(peer), review.turn == turns[slot.id],
              review.attempt == slot.attempt, store.approvals[index].threadID == slot.thread else {
            throw DesktopError("No pending parent review for this slot. Check azel_list_agents.")
        }
        let prompt = store.approvals[index]
        if !answer {
            var result = review.details
            result["request_id"] = review.id.uuidString
            result["slot"] = slot.id
            result["attempt"] = slot.attempt
            result["harness"] = slot.harness.rawValue
            result["task"] = slot.task
            return result
        }
        guard args["request_id"] as? String == review.id.uuidString else {
            throw DesktopError("This request is no longer current. Inspect the pending request again.")
        }
        let decision = args["decision"] as? String
        switch decision {
        case "ask_user":
            store.approvals[index].review = nil
        case "approve", "decline":
            let choice = decision == "approve" ? "accept" : "decline"
            try store.sendApproval(prompt, choice: choice, to: peer)
            store.approvals.remove(at: index)
        default:
            throw DesktopError("Choose approve, decline or ask_user.")
        }
        updateDecision(for: slot.id, deferredByParent: decision == "ask_user")
        store.updateDisplay()
        return summary(slot)
    }
}
