import Foundation

/// Index the same conversation that the inspector renders. A turn can include
/// steering messages or split into many rows, so only the coordinator's prompts
/// identify new assignments.
struct AgentTranscript: Equatable {
    struct Section: Equatable {
        let task: String
        let startedAt: Date?
        let toolCount: Int
        let turns: Range<Int>
    }

    let turns: [TranscriptTurn]
    private(set) var sections: [Int: Section] = [:]

    init(_ history: [ChatMessage], agent: DesktopAgent, previous: [TranscriptTurn] = []) {
        var items = history
        var starts: [(message: String, task: String, time: Date?)] = []
        if let slot = agent.slotID {
            for index in items.indices where items[index].role == .user {
                let item = items[index]
                guard item.text.hasPrefix("You are Azel subagent \(slot),"),
                      let divider = item.text.range(of: "\nTask from parent:\n") else { continue }
                let task = String(item.text[divider.upperBound...])
                starts.append((item.id, task, item.sentAt))
                items[index].text = task
            }
        }
        turns = TranscriptTurn.partition(items, splittingAtRequests: true, reusing: previous)
        guard !starts.isEmpty else { return }

        // A failed launch may never have reached the harness. Only infer missing
        // descriptions in old runs if the complete sequence is present.
        let complete = starts.count == agent.assignments.count
        let boundaries = Set(starts.map(\.message))
        let indices = turns.indices.filter { boundaries.contains(turns[$0].id) }
        guard indices.count == starts.count else { return }
        for index in starts.indices {
            let start = starts[index]
            let assignment: AgentAssignment
            if complete {
                assignment = agent.assignments[index]
            } else {
                let matches = agent.assignments.filter { $0.task == start.task }
                guard matches.count == 1, let match = matches.first else { continue }
                assignment = match
            }
            let end = index + 1 < indices.count ? indices[index + 1] : turns.endIndex
            let range = indices[index]..<end
            let tools = turns[range].reduce(0) { total, turn in
                total + turn.messages.lazy.filter { $0.role == .tool && $0.toolKind != .agent }.count
            }
            sections[assignment.id] = Section(task: start.task, startedAt: start.time, toolCount: tools, turns: range)
        }
    }
}
