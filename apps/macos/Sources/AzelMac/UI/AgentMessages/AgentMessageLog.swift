import Foundation

/// A slot ID is local to one run. Never join two mailboxes by slot name.
struct AgentMessageRun: Identifiable {
    let record: AgentRecord
    let agents: [DesktopAgent]
    let started: Date?
    var id: UUID { record.id }

    @MainActor static func runs(in history: AgentHistory, parent: String) -> [Self] {
        guard let groups = history.agentsByParent[parent] else { return [] }
        return groups.compactMap { id, agents -> Self? in
            guard !agents.isEmpty, let record = history.records[id] else { return nil }
            let started = agents.compactMap { $0.assignments.first?.startedAt }.min()
            return Self(record: record, agents: agents, started: started ?? record.mail.first?.sentAt)
        }.sorted {
            if $0.started == $1.started { return $0.id.uuidString < $1.id.uuidString }
            return ($0.started ?? .distantPast) < ($1.started ?? .distantPast)
        }
    }

    // Both streams are append-only. A transcript delta or a mailbox read has no effect on the plot.
    struct Revision: Equatable {
        let run: UUID
        let messages: Int
        let tasks: [Int]
        let filter: AgentMessageLog.Filter
    }

    func revision(_ filter: AgentMessageLog.Filter) -> Revision {
        Revision(run: id, messages: record.mail.count, tasks: record.slots.map(\.attempt), filter: filter)
    }
}

final class AgentMessageLog: Sendable {
    enum Filter: String, CaseIterable {
        case all = "All activity"
        case main = "With Main"
        case peers = "Between subagents"
    }

    struct Lane {
        let agentID: String?
        let label: String
        let name: String
        let swatch: String?
    }

    struct Row {
        let from: Int
        let to: Int
        let kind: String?
        let date: Date?
        let sequence: Int?
        let text: String
    }

    let lanes: [Lane]
    let rows: [Row]
    let revision: AgentMessageRun.Revision

    init(_ run: AgentMessageRun, filter: Filter = .all) {
        revision = run.revision(filter)
        var lanes = [Lane(agentID: nil, label: "Main", name: "Main", swatch: nil)]
        var indices = ["parent": 0]
        for agent in run.agents {
            guard let slot = agent.slotID else { continue }
            indices[slot] = lanes.count
            lanes.append(Lane(agentID: agent.id, label: slot, name: agent.displayName, swatch: agent.swatch))
        }
        self.lanes = lanes

        // Tasks are stored on slots. Merge their start times with the single ordered mailbox,
        // which already includes both directions of peer traffic and all terminal reports.
        var tasks: [Row] = []
        if filter != .peers {
            for slot in run.record.slots {
                guard let to = indices[slot.id], let history = slot.taskHistory else { continue }
                for (i, task) in history.enumerated() {
                    tasks.append(Row(from: 0, to: to, kind: i == 0 ? "Task" : "Follow-up",
                                     date: task.startedAt, sequence: nil, text: task.text))
                }
            }
            tasks.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        }
        var pending = tasks[...]
        var rows: [Row] = []
        rows.reserveCapacity(run.record.mail.count + tasks.count)
        for item in run.record.mail {
            guard let from = indices[item.from], let to = indices[item.to] else { continue }
            let involvesMain = from == 0 || to == 0
            if filter == .main && !involvesMain || filter == .peers && involvesMain { continue }
            while let date = item.sentAt, let task = pending.first, let start = task.date, start <= date {
                rows.append(task)
                pending.removeFirst()
            }
            let kind = item.kind == "completed" || item.kind == "message" ? nil : item.kind.capitalized
            rows.append(Row(from: from, to: to, kind: kind, date: item.sentAt,
                            sequence: item.sequence, text: item.text))
        }
        rows.append(contentsOf: pending)
        self.rows = rows
    }
}
