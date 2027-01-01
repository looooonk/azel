import Foundation

/// Stored with the slot. The report and messages already live in the run's mailbox.
struct AgentTask: Codable, Equatable {
    let text: String
    let startedAt: Date
    var endedAt: Date?
}

struct AgentAssignment: Identifiable, Equatable {
    let id: Int
    let task: String
    let status: AgentSlot.Status
    let startedAt: Date?
    let endedAt: Date?
    let messages: [AgentMail]
    let result: String

    var duration: TimeInterval? {
        guard let startedAt, let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt))
    }
}

extension AgentSlot {
    /// A slot works on one task at a time. A terminal report ends the group of messages
    /// for that task, including in runs saved before Azel kept the earlier task descriptions.
    func assignments(in mail: [AgentMail]) -> [AgentAssignment] {
        var assignments: [AgentAssignment] = []
        var messages: [AgentMail] = []
        func append(status: Status, result: String) {
            let index = assignments.count
            let saved = taskHistory.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            let latest = index + 1 == attempt
            assignments.append(AgentAssignment(id: index + 1, task: saved?.text ?? (latest ? task : ""),
                                               status: status, startedAt: saved?.startedAt, endedAt: saved?.endedAt,
                                               messages: messages, result: result))
            messages.removeAll()
        }
        for item in mail where item.from == id || item.to == id {
            if item.kind == "message" {
                messages.append(item)
            } else if item.from == id, let outcome = Status(rawValue: item.kind) {
                append(status: outcome, result: item.text)
            }
        }
        // Active tasks and runs stopped as a group have no final mail.
        if assignments.count < attempt {
            append(status: status, result: result)
        }
        return assignments
    }
}
