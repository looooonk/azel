import Foundation
import Observation

/// The edit has its own Markdown source. The ordinary draft and its attachments
/// stay untouched while this message occupies the composer.
@Observable
final class PromptEdit: Identifiable {
    let chat: String
    let turn: String
    let previous: String?
    let latest: String
    var text: String
    let attachments: [JSONObject]
    let inPlace: Bool
    var saving = false

    init(session: DesktopSession, message: ChatMessage, turn: String, previous: String?, latest: String) {
        chat = session.id
        self.turn = turn
        self.previous = previous
        self.latest = latest
        text = message.originalInput?.text ?? message.text
        attachments = message.originalInput?.attachments ?? []
        inPlace = session.harness == .codex && !session.legacyHistory
    }
}

private enum CopyBoundary {
    case through(String)
    case before(String)
    case empty
}

@MainActor
extension DesktopStore {
    /// Resolve the prompt against the raw transcript. A long interrupted turn
    /// can occupy many independently windowed rows. Steers don't start turns.
    func editTarget(_ message: ChatMessage) -> PromptEdit? {
        guard editingPrompt == nil, let session = selected, !busy, !session.active, !loading, canChangeChat,
              message.role == .user, let items = threadStates[session.id]?.items,
              let latest = items.last?.finishedTurnID,
              let index = items.lastIndex(where: { $0.id == message.id }),
              let turn = items[index...].first(where: { $0.role == .separator })?.finishedTurnID else { return nil }
        let prior = items[..<index].last { $0.role == .separator || $0.role == .user }
        guard prior?.role != .user else { return nil }
        return PromptEdit(session: session, message: message, turn: turn, previous: prior?.finishedTurnID, latest: latest)
    }

    func fork(after turn: String) async throws {
        guard let source = selected, canChangeChat, !loading,
              threadStates[source.id]?.items.contains(where: { $0.finishedTurnID == turn }) == true else {
            throw DesktopError("This turn is no longer available.")
        }
        try await openCopy(of: source, boundary: .through(turn))
    }

    /// A copy owns a new subscription and an empty draft. Opening it through
    /// the normal selection path preserves the source's draft and running work.
    private func openCopy(of source: DesktopSession, boundary: CopyBoundary) async throws {
        sending = true
        defer { sending = false }
        let choices = composerChoices
        let peer = try await connect(source.harness)
        var fields = choices.threadParameters
        fields["cwd"] = source.cwd
        var method = "thread/fork"
        switch boundary {
        case .through(let id): fields["lastTurnId"] = id
        case .before(let id): fields["beforeTurnId"] = id
        case .empty: method = "thread/start"
        }
        let parent = threadStates[source.id]?.unsentForkSource ?? source.threadID
        if method == "thread/fork" { fields["threadId"] = parent }
        if source.harness == .codex {
            fields["deferGoalContinuation"] = true
            fields["excludeTurns"] = true
        }
        if let roots = currentProject?.roots, roots.count > 1 {
            fields[source.harness == .codex ? "runtimeWorkspaceRoots" : "workspaceRoots"] = roots
        }
        let reply = try await peer.request(method, fields)
        guard let raw = reply["thread"] as? JSONObject,
              var copy = DesktopSession(raw, harness: source.harness), copy.id != source.id else {
            throw DesktopError("The runtime did not return a new conversation.")
        }
        let state = ThreadViewState()
        ChatSettings(choices).apply(to: state, harness: source.harness)
        state.configuredPermissions = choices.configured
        let speeds = threadStates[source.id]?.speeds ?? [:]
        if source.harness == .codex {
            do {
                let snapshot = try await peer.readThread(["threadId": copy.threadID], pages: true)
                state.apply(try await snapshot.history(peer: peer, speeds: speeds), subscribed: true)
            } catch {
                _ = try? await peer.request("thread/unsubscribe", ["threadId": copy.threadID])
                throw error
            }
        } else {
            state.apply(await ThreadHistory.read(raw, speeds: speeds), subscribed: true)
        }
        guard !peer.closed else { throw DesktopError("The runtime disconnected while copying the conversation.") }
        if source.harness == .claude { state.unsentForkSource = parent }
        state.resumed = true
        copy.title = source.title + " (fork)"
        copy.updatedAt = Date()
        copy.projectID = source.projectID
        pendingProjects[copy.id] = source.projectID
        threadStates[copy.id] = state
        sessionReads[source.harness]?.created(copy)
        sessionIndex[copy.id] = copy
        rebuildSessions()
        await saveSettings(choices, of: copy)
        sending = false
        open(copy)
        savePendingProject(copy)
        if source.harness == .codex { Task { try? await readGoal(copy, peer: peer) } }
    }

    func retry(_ edit: PromptEdit) async throws {
        guard editingPrompt === edit, !edit.saving else { return }
        let text = edit.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !edit.attachments.isEmpty else { throw DesktopError("Enter a message.") }
        guard let source = selected, source.id == edit.chat, !busy, !source.active, !loading, canChangeChat,
              threadStates[source.id]?.items.last?.finishedTurnID == edit.latest else {
            throw DesktopError("The conversation changed. Reopen the message to try again.")
        }
        edit.saving = true
        defer { edit.saving = false }
        if edit.inPlace {
            try await revert(source, edit: edit)
        } else if source.harness == .antigravity {
            try await openCopy(of: source, boundary: edit.previous.map(CopyBoundary.through) ?? .empty)
        } else {
            try await openCopy(of: source, boundary: .before(edit.turn))
        }
        guard !busy, canChangeChat, !loading else {
            throw DesktopError("The conversation is busy. Check its history before retrying.")
        }
        editingPrompt = nil
        let input = ComposerInput(blocks: Self.turnInput(text, attachments: edit.attachments))
        submitInput(input, title: text) { delivered in
            if !delivered { self.restoreDraft(input, text: text) }
        }
    }

    private func revert(_ source: DesktopSession, edit: PromptEdit) async throws {
        sending = true
        defer { sending = false; updateDisplay() }
        let peer = try await connect(.codex)
        let (_, state) = try await prepareThread(source, peer: peer, choices: composerChoices, directory: source.cwd,
                                                 project: currentProject, title: source.title)
        guard state.turnID == nil, state.items.last?.finishedTurnID == edit.latest,
              state.items.contains(where: { $0.finishedTurnID == edit.turn }) else {
            throw DesktopError("The conversation changed. Reopen the message to try again.")
        }
        _ = try await peer.request("thread/revert", ["threadId": source.threadID, "beforeTurnId": edit.turn])
        state.lastTotalOutput = nil
        // The server has committed the revert. Keep only the retained prefix
        // even if rebuilding its sources or agent list fails.
        let keep = edit.previous.flatMap { previous in
            state.items.lastIndex { $0.finishedTurnID == previous }.map { $0 + 1 }
        } ?? 0
        let removed = Set(state.items[keep...].map(\.id))
        approvals.removeAll { prompt in
            guard prompt.harness == source.harness, prompt.threadID == source.threadID,
                  case .assistant(let id) = prompt.source else { return false }
            return removed.contains(id)
        }
        state.items.removeSubrange(keep...)
        state.activity = ConversationActivity()
        let snapshot = try await peer.readThread(["threadId": source.threadID], pages: true)
        let history = try await snapshot.history(peer: peer, speeds: state.speeds)
        guard state.turnID == nil, !peer.closed else { throw DesktopError("Reopen the conversation to check its latest turn.") }
        state.apply(history, subscribed: true)
        guard state.turnID == nil, state.items.last?.finishedTurnID == edit.previous else {
            throw DesktopError("The conversation changed during the edit. Check its history before sending.")
        }
        Task { try? await readGoal(source, peer: peer) }
        Task { try? await refreshQueue(source.threadID, from: source.harness) }
    }
}
