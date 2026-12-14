import Foundation

/// The part of a runtime event that needs image decoding, source discovery or
/// a replay of the turn's items. It only reads immutable protocol data.
struct RuntimeItems {
    var activity: ConversationActivity
    var questions: [JSONObject] = []
    var messages: [ChatMessage] = []

    init(method: String, params: JSONObject, activity: ConversationActivity, cwd: String?) {
        self.activity = activity
        let items: [JSONObject]
        if method == "turn/completed" {
            let turn = params["turn"] as? JSONObject
            items = turn?["items"] as? [JSONObject] ?? []
        } else {
            items = (params["item"] as? JSONObject).map { [$0] } ?? []
        }
        messages.reserveCapacity(items.count)
        for raw in items {
            if raw["questions"] != nil { questions.append(raw) }
            self.activity.record(raw, cwd: cwd)
            guard var message = ChatMessage.fromItem(raw) else { continue }
            // Searches and image views may only signal progress through the event name.
            if message.role == .tool && !message.isAgentUpdate {
                if method == "item/started", message.toolStatus == nil { message.toolStatus = "inProgress" }
                if method == "item/completed", message.toolStatus == "inProgress" { message.toolStatus = "completed" }
            }
            messages.append(message)
        }
    }
}

@MainActor
extension DesktopStore {
    /// RuntimePeer awaits each callback before delivering another packet. A
    /// following delta or reply must never overtake the item that it updates.
    func receiveFromRuntime(_ event: JSONObject, peer: RuntimePeer, at time: TimeInterval) async {
        let source = peer.harness
        guard let method = event["method"] as? String,
              method == "item/started" || method == "item/completed" || method == "turn/completed",
              let params = event["params"] as? JSONObject, let thread = params["threadId"] as? String else {
            receive(event, from: source, at: time)
            return
        }
        let key = "\(source.rawValue)/\(thread)"
        guard let state = threadStates[key] else {
            receive(event, from: source, at: time)
            return
        }
        let turn = method == "turn/completed" ? (params["turn"] as? JSONObject)?["id"] : params["turnId"]
        guard state.acceptsEvent(for: turn as? String) else { return }
        let previous = state.activity
        let cwd = sessionIndex[key]?.cwd
        let items = await Task.detached(priority: .userInitiated) {
            RuntimeItems(method: method, params: params, activity: previous, cwd: cwd)
        }.value
        guard !peer.closed else { return }
        // Switching chats can unload the history while the parser is working.
        let current = state === threadStates[key] && state.activity == previous
        receive(event, from: source, at: time, prepared: current ? items : nil)
    }

    func applyItems(_ prepared: RuntimeItems?, method: String, params: JSONObject, thread: String,
                    state: ThreadViewState, source: Harness) {
        let items = prepared ?? RuntimeItems(method: method, params: params, activity: state.activity,
                                             cwd: sessionIndex["\(source.rawValue)/\(thread)"]?.cwd)
        for raw in items.questions {
            receiveQuestions(in: raw, thread: thread, state: state, harness: source)
        }
        state.activity = items.activity
        state.putBatch(items.messages)
    }
}
