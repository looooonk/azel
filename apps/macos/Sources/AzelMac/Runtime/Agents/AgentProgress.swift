import Foundation

/// Transient signals for the parent. Silence may be legitimate (for example,
/// a long build). Only the parent or the user decides whether to stop a task.
struct AgentProgress {
    var lastActivity = ContinuousClock.now
    var activity = "starting"
    var decision: String?
    var notified = false

    var idleSeconds: Int { max(0, Int(lastActivity.duration(to: .now).components.seconds)) }

    mutating func observe(_ method: String, _ params: JSONObject) {
        switch method {
        case "turn/started", "item/completed":
            activity = "running"
        case "item/started":
            activity = (params["item"] as? JSONObject)?["type"] as? String ?? "running"
        case "turn/modelActivity":
            guard let type = (params["activity"] as? JSONObject)?["type"] as? String,
                  type == "generating" || type == "toolInput" else { return }
            activity = type
        default:
            guard method.hasPrefix("item/"), method.hasSuffix("/delta") || method.hasSuffix("/outputDelta") else { return }
        }
        lastActivity = .now
        notified = false
    }
}

extension AgentRun {
    func summary(_ slot: AgentSlot) -> JSONObject {
        var value = slot.summary
        if let state = progress[slot.id] {
            value["activity"] = state.activity
            value["idleSeconds"] = state.idleSeconds
            value["waitingFor"] = state.decision
        }
        return value
    }

    func updateDecision(for role: String) {
        guard var state = progress[role] else { return }
        let prefix = "\(record.id)/\(role)/"
        let prompt = store?.approvals.first { $0.id.hasPrefix(prefix) }
        let decision = prompt.map { $0.form == nil ? "userApproval" : "userInput" }
        guard decision != state.decision else { return }
        state.decision = decision
        state.lastActivity = .now
        state.notified = false
        progress[role] = state
        alerts[role] = nil
        if let decision {
            // Don't copy command text or permission details into another model's context.
            let reason = decision == "userApproval" ? "user approval" : "user input"
            alerts[role] = "\(role) is waiting for \(reason) in Azel."
            notifyParent()
        }
    }

    /// A busy parent might work for hours between mailbox polls. Use the
    /// normal steering path when possible, retaining alerts if delivery fails.
    private func notifyParent() {
        guard waiting["parent"] == nil else { return }
        guard let turn = turns["parent"] else { advance(); return }
        guard let peer = peers["parent"], peer.harness != .antigravity, let parent else { return }
        let pending = alerts
        Task {
            guard !closed, turns["parent"] == turn else { return }
            let current = pending.filter { alerts[$0.key] == $0.value }
            guard !current.isEmpty else { return }
            let text = "[Azel coordination] " + current.values.sorted().joined(separator: "\n")
            let params: JSONObject = ["threadId": parent.threadID, "expectedTurnId": turn,
                                      "input": DesktopStore.turnInput(text, attachments: []),
                                      "clientUserMessageId": UUID().uuidString]
            do {
                _ = try await peer.request("turn/steer", params)
                for (role, alert) in current where alerts[role] == alert { alerts[role] = nil }
            } catch { /* azel_wait or the completion gate will deliver them. */ }
        }
    }

    func monitorProgress() {
        guard progressMonitor == nil else { return }
        progressMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, !self.closed else { return }
                self.checkProgress()
            }
        }
    }

    func checkProgress() {
        var changed = false
        for (role, state) in progress {
            guard !state.notified, state.idleSeconds >= 600 else { continue }
            changed = true
            progress[role]?.notified = true
            alerts[role] = "\(role) has had no visible activity for \(state.idleSeconds) seconds. Check its status."
        }
        if changed { notifyParent() }
    }
}
