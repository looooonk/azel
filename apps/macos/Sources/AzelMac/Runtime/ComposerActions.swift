import Foundation

struct ComposerPlugin: Identifiable, Equatable {
    let id: String
    let name: String
    let title: String
    let detail: String?
    let icon: String?

    init?(_ raw: JSONObject) {
        guard raw["installed"] as? Bool == true, raw["enabled"] as? Bool == true,
              raw["availability"] as? String != "DISABLED_BY_ADMIN",
              let id = raw["id"] as? String, let name = raw["name"] as? String else { return nil }
        self.id = id
        self.name = name
        let interface = raw["interface"] as? JSONObject
        title = interface?["displayName"] as? String ?? name
        detail = interface?["shortDescription"] as? String
        icon = interface?["composerIcon"] as? String ?? interface?["logo"] as? String
    }

    var input: JSONObject { ["type": "mention", "name": name, "path": "plugin://\(id)"] }
}

struct ComposerGoal: Equatable {
    let objective: String
    let status: String
    let tokenBudget: Int?
    let tokensUsed: Int
    let timeUsedSeconds: Int
    let updatedAt: Date

    init?(_ raw: JSONObject?) {
        guard let raw, let objective = raw["objective"] as? String, let status = raw["status"] as? String else { return nil }
        self.objective = objective
        self.status = status
        tokenBudget = raw["tokenBudget"] as? Int
        tokensUsed = raw["tokensUsed"] as? Int ?? 0
        timeUsedSeconds = max(0, raw["timeUsedSeconds"] as? Int ?? 0)
        updatedAt = (raw["updatedAt"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date()
    }

    func elapsed(at now: Date, runningSince: Date?) -> String {
        var seconds = timeUsedSeconds
        if status == "active", let runningSince {
            let elapsed = now.timeIntervalSince(max(runningSince, updatedAt))
            if elapsed > 0, let extra = Int(exactly: elapsed.rounded(.down)) {
                seconds += min(extra, Int.max - seconds)
            }
        }
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds / 60 % 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }

    var statusLabel: String {
        switch status {
        case "budgetLimited": "Budget reached"
        case "usageLimited": "Usage limit reached"
        default: status.capitalized
        }
    }
}

enum GoalChange {
    case set(objective: String, budget: Int?, resume: Bool = false, removeBudget: Bool = false)
    case status(String)
    case clear
}

@MainActor
extension DesktopStore {
    func goalsEnabled() async throws -> Bool {
        let peer = try await connect(.codex)
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            var params: JSONObject = ["limit": 500]
            if let cursor { params["cursor"] = cursor }
            let reply = try await peer.request("experimentalFeature/list", params)
            if let feature = (reply["data"] as? [JSONObject])?.first(where: { $0["name"] as? String == "goals" }) {
                return feature["enabled"] as? Bool == true
            }
            cursor = reply["nextCursor"] as? String
            if let cursor, !seen.insert(cursor).inserted { throw DesktopError("The feature list repeated a page.") }
        } while cursor != nil
        return false
    }

    func installedPlugins(in directory: String) async throws -> [ComposerPlugin] {
        let peer = try await connect(.codex)
        let reply = try await peer.request("plugin/installed", ["cwds": [directory]])
        let marketplaces = reply["marketplaces"] as? [JSONObject] ?? []
        var found = Set<String>()
        return marketplaces.flatMap { $0["plugins"] as? [JSONObject] ?? [] }
            .compactMap(ComposerPlugin.init).filter { found.insert($0.id).inserted }
    }

    func applyGoal(_ goal: ComposerGoal?, to key: String) {
        guard let state = threadStates[key] else { return }
        state.goalRevision += 1
        state.goal = goal
        if selected?.id == key { self.goal = goal }
        else if let thread = sessionIndex[key] { releaseIfIdle(thread) }
    }

    func readGoal(_ session: DesktopSession, peer: RuntimePeer) async throws {
        guard session.harness == .codex, let state = threadStates[session.id] else { return }
        let revision = state.goalRevision
        let reply = try await peer.request("thread/goal/get", ["threadId": session.threadID])
        if revision == state.goalRevision {
            applyGoal(ComposerGoal(reply["goal"] as? JSONObject), to: session.id)
        }
    }

    func changeGoal(_ change: GoalChange) async throws {
        guard harness == .codex, canChangeChat, !loading else { throw DesktopError("The conversation is still loading.") }
        let existing = selected
        let choices = composerChoices
        let project = currentProject
        let directory = cwd
        var fields: JSONObject = ["origin": "user"]
        switch change {
        case .set(let objective, let budget, let resume, let removeBudget):
            let title = objective.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw DesktopError("Enter a goal.") }
            fields["objective"] = title
            if let budget {
                guard budget > 0 else { throw DesktopError("The token budget must be positive.") }
                fields["tokenBudget"] = budget
            } else if removeBudget {
                // An omitted field preserves the old limit. Only clear a
                // limit that the user actually saw and removed in the editor.
                fields["tokenBudget"] = NSNull()
            }
            if resume { fields["status"] = "active" }
        case .status(let status): fields["status"] = status
        case .clear: break
        }

        sending = true
        defer { sending = false; updateDisplay() }
        let peer = try await connect(.codex)
        let (thread, state) = try await prepareThread(existing, peer: peer, choices: choices, directory: directory,
                                                      project: project, title: fields["objective"] as? String ?? "Goal")
        fields["threadId"] = thread.threadID
        if case .clear = change {
            _ = try await peer.request("thread/goal/clear", fields)
            applyGoal(nil, to: thread.id)
        } else {
            // An active goal can start its own turn as soon as the server accepts it.
            if state.turnID == nil, fields["status"] as? String != "paused" {
                var settings = choices.turnParameters(roots: project?.roots ?? [])
                settings["threadId"] = thread.threadID
                _ = try await peer.request("thread/settings/update", settings)
                await saveSettings(choices, of: thread)
            }
            let reply = try await peer.request("thread/goal/set", fields)
            guard let saved = ComposerGoal(reply["goal"] as? JSONObject) else { throw DesktopError("The runtime returned an invalid goal.") }
            applyGoal(saved, to: thread.id)
        }
        savePendingProject(thread)
    }
}
