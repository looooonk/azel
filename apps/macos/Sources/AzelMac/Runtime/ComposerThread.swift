import Foundation

@MainActor
extension DesktopStore {
    var composerChoices: ComposerChoices {
        let speed = fastMode ? models.first { $0.id == model }?.fastTier : nil
        return ComposerChoices(harness: harness, permission: permission, model: model, effort: effort,
                               fastTier: speed, planMode: planMode,
                               configured: permission == ConfiguredPermissions.title ? selectedPermissions : nil)
    }

    func prepareThread(_ existing: DesktopSession?, peer: RuntimePeer, choices: ComposerChoices, directory: String,
                       project: DesktopProject?, title: String) async throws -> (DesktopSession, ThreadViewState) {
        let state: ThreadViewState
        let thread: DesktopSession
        var start = choices.threadParameters
        if let existing {
            thread = existing
            state = threadStates[thread.id] ?? ThreadViewState()
            threadStates[thread.id] = state
            if let release = state.release { await release.value }
            if !state.resumed {
                start["threadId"] = thread.threadID
                _ = try await peer.request("thread/resume", start) { reply in
                    if let raw = reply["thread"] as? JSONObject {
                        let history = await ThreadHistory.read(raw, speeds: state.speeds)
                        state.apply(history, subscribed: true)
                    }
                    state.resumed = true
                }
            }
        } else {
            if directory == Self.defaultWorkspace.path {
                try FileManager.default.createDirectory(at: Self.defaultWorkspace, withIntermediateDirectories: true)
            }
            start["cwd"] = directory
            if let roots = project?.roots, roots.count > 1 {
                start[peer.harness == .codex ? "runtimeWorkspaceRoots" : "workspaceRoots"] = roots
            }
            let reply = try await peer.request("thread/start", start)
            guard let raw = reply["thread"] as? JSONObject,
                  var newSession = DesktopSession(raw, harness: peer.harness) else {
                throw DesktopError("The runtime returned an invalid conversation.")
            }
            newSession.title = String((DesktopSession.firstLine(title) ?? newSession.title).prefix(90))
            newSession.updatedAt = Date()
            newSession.projectID = project?.id
            thread = newSession
            state = threadStates[thread.id] ?? ThreadViewState()
            state.resumed = true
            threadStates[thread.id] = state
            if let project { pendingProjects[thread.id] = project.id }
            sessionIndex[thread.id] = thread
            for index in outgoing.indices where outgoing[index].chat == nil { outgoing[index].chat = thread.id }
            selected = thread
            rebuildSessions()
        }

        return (thread, state)
    }

    func savePendingProject(_ thread: DesktopSession) {
        if let projectID = pendingProjects[thread.id] {
            Task {
                do {
                    let manager = try await connect(.claude)
                    _ = try await manager.request("project/assign", ["projectId": projectID, "harness": thread.harness.rawValue, "threadId": thread.threadID])
                    try await fetchProjects(manager)
                    pendingProjects[thread.id] = nil
                } catch { notice = "Could not save this chat’s project: \(error.localizedDescription)" }
            }
        }
    }
}
