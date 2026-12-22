import Foundation

extension QueuedMessage {
    var afterAgents: Bool { id.hasPrefix("after-agents/") }
}

/// A managed request can span several harness turns. Hold Tab submissions
/// until synthesis ends, then hand them to the ordinary conversation.
@MainActor
extension DesktopStore {
    func drainAgentQueue(_ thread: DesktopSession, state: ThreadViewState, first: QueuedMessage? = nil,
                         choices: ComposerChoices? = nil, roots: [String]? = nil) {
        guard !state.drainingAgents, let first = first ?? state.queue.first(where: \.afterAgents) else { return }
        let choices = choices ?? composerChoices
        let roots = roots ?? currentProject?.roots ?? []
        state.drainingAgents = true
        updateDisplay()
        Task {
            defer {
                state.drainingAgents = false
                updateDisplay()
            }
            do {
                let peer = try await connect(thread.harness)
                if !state.resumed {
                    var start = choices.threadParameters
                    start["threadId"] = thread.threadID
                    try await peer.resume(thread.threadID, parameters: start, state: state)
                }
                var next: QueuedMessage? = first
                while let queued = next, let index = state.queue.firstIndex(where: { $0.id == queued.id }) {
                    let message = state.queue.remove(at: index)
                    let starting = state.turnID == nil
                    var params: JSONObject = starting ? choices.turnParameters(roots: roots) : [:]
                    params["threadId"] = thread.threadID
                    params["input"] = Self.turnInput(message.text, attachments: message.attachments)
                    params["clientUserMessageId"] = UUID().uuidString
                    do {
                        let reply = try await peer.request(starting ? "turn/start" : "thread/queue/add", params)
                        state.acknowledgeStart(reply)
                    } catch {
                        state.queue.insert(message, at: 0)
                        throw error
                    }
                    next = state.queue.first(where: \.afterAgents)
                }
            } catch { notice = error.localizedDescription }
        }
    }
}
