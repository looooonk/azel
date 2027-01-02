import Foundation

/// The allocation for one submission, either chosen in the composer or taken
/// from the defaults in Settings. Its rows resolve to immutable slots before
/// any parent or child is allowed to start.
struct AgentPlan: Equatable, Codable {
    enum Mode: String, CaseIterable, Codable { case automatic = "Default", disabled = "Disabled", selected = "Configured" }
    /// Agents that share a model and effort. A row without agents keeps a harness's choice for the next one added.
    struct Row: Identifiable, Equatable, Codable {
        var id = UUID()
        var harness: Harness
        var model: String
        var effort: String
        var count = 1
    }

    // Each slot needs a Unix listener in the hub. Reject malformed saved
    // allocations before expanding them, using the host's descriptor budget.
    static var listenerCapacity: Int { Int(getdtablesize()) - 1 }
    var mode = Mode.automatic
    var rows: [Row] = []
    var required = true
    var configuredCount: Int {
        var total = 0
        for row in rows {
            guard row.count >= 0, row.count <= Int.max - total else { return Int.max }
            total += row.count
        }
        return total
    }
    var count: Int { mode == .selected ? configuredCount : 0 }
    private var allocatable: Bool {
        count > 0 && count <= Self.listenerCapacity
    }

    var policy: String {
        switch mode {
        case .automatic: "Automatic"
        case .disabled: "Off"
        case .selected: required ? "Use all" : "As needed"
        }
    }

    /// The plan with no agents, which keeps the model and effort chosen for each harness.
    func cleared(_ mode: Mode = .automatic) -> AgentPlan {
        var harnesses: Set<Harness> = []
        var plan = AgentPlan(mode: mode, rows: rows.filter { harnesses.insert($0.harness).inserted })
        for index in plan.rows.indices { plan.rows[index].count = 0 }
        return plan
    }

    /// The saved text of a default plan, or nil for the standard one.
    var encoded: String? {
        guard self != AgentPlan() else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Reads a saved default plan. Unreadable or impossible allocations fall back to the standard one.
    static func stored(_ text: String?) -> AgentPlan {
        guard let text, let plan = try? JSONDecoder().decode(AgentPlan.self, from: Data(text.utf8)),
              plan.mode == .selected ? plan.allocatable : plan.rows.allSatisfy({ $0.count == 0 }) else { return AgentPlan() }
        return plan
    }

    func resolve(_ catalog: [Harness: [ModelChoice]], parent: ComposerChoices) throws -> [AgentSlot] {
        guard mode == .selected else { return [] }
        guard allocatable else {
            throw DesktopError("Select at least one agent and keep the roster within the system’s open file limit.")
        }
        guard parent.effort != "ultracode" else { throw DesktopError("Choose a regular effort level for managed subagents.") }
        var slots: [AgentSlot] = []
        for row in rows where row.count > 0 {
            guard let choice = catalog[row.harness]?.first(where: { $0.id == row.model && !$0.orchestrates }),
                  row.effort != "ultracode",
                  choice.efforts.isEmpty ? row.effort.isEmpty : choice.efforts.contains(row.effort) else {
                throw DesktopError("Check the model and effort for \(row.harness.title). That combination is unavailable.")
            }
            if parent.configured != nil && row.harness != parent.harness {
                throw DesktopError("A custom Codex permission profile cannot be applied to \(row.harness.title). Choose a standard permission mode.")
            }
            for _ in 0..<row.count {
                slots.append(AgentSlot(id: "a\(slots.count + 1)", harness: row.harness,
                                       model: choice.resolvedID, effort: row.effort))
            }
        }
        return slots
    }
}

struct AgentSlot: Codable, Equatable, Identifiable {
    enum Status: String, Codable {
        case reserved, starting, running, completed, failed, interrupted, unused
        var active: Bool { self == .starting || self == .running }
    }
    let id: String
    let harness: Harness
    let model: String
    let effort: String
    var name = ""
    var thread: String?
    var previousThreads: [String]?
    var task = ""
    var result = ""
    var status = Status.reserved
    var attempt = 0
    /// Older runs saved only the latest task and the attempt count.
    var taskHistory: [AgentTask]?

    var wasAssigned: Bool { attempt > 0 }

    mutating func begin(_ text: String) {
        status = .starting
        attempt += 1
        task = text
        result = ""
        if taskHistory == nil { taskHistory = [] }
        taskHistory?.append(AgentTask(text: text, startedAt: Date()))
    }

    mutating func finish(_ status: Status, result: String = "") {
        self.status = status
        self.result = String(result.prefix(3000))
        if let last = taskHistory?.indices.last { taskHistory?[last].endedAt = Date() }
    }

    var summary: JSONObject {
        ["slot": id, "harness": harness.rawValue, "model": model, "effort": effort,
         "status": status.rawValue, "name": name, "attempt": attempt]
    }

    func choices(parent: ComposerChoices, review: Bool) -> ComposerChoices {
        let readOnly = review || parent.planMode || ["Read only", "Plan mode"].contains(parent.permission)
        let permission: String
        if readOnly { permission = harness == .codex ? "Read only" : "Plan mode" }
        else if harness == parent.harness || parent.permission == "Full Access" { permission = parent.permission }
        else { permission = "Ask for approval" }
        return ComposerChoices(harness: harness, permission: permission, model: model, effort: effort,
                               fastTier: nil, planMode: readOnly && harness.bridged,
                               configured: readOnly ? nil : parent.configured)
    }
}

struct AgentMail: Codable, Equatable {
    let sequence: Int
    let from: String
    let to: String
    let kind: String
    let text: String
    var sentAt: Date?
    var wire: JSONObject { ["seq": sequence, "from": from, "to": to, "kind": kind, "text": text] }
}

struct AgentRecord: Codable {
    var id = UUID()
    var parent = ""
    var slots: [AgentSlot]
    var mail: [AgentMail] = []
    var cursors: [String: Int] = [:]
    var finished = false

    func key(_ slot: AgentSlot) -> String { "\(id)/\(slot.id)" }

    var agents: [DesktopAgent] {
        slots.filter(\.wasAssigned).map { slot in
            DesktopAgent(id: key(slot), agentHarness: slot.harness, agentThread: slot.thread, previousThreads: slot.previousThreads ?? [], slotID: slot.id,
                         assignments: slot.assignments(in: mail),
                         name: slot.name.isEmpty ? slot.id : slot.name,
                         status: slot.status == .starting ? "pendingInit" : slot.status.rawValue,
                         summary: slot.result.isEmpty ? slot.task : slot.result, model: slot.model, effort: slot.effort)
        }
    }
}

/// One file per run, separate from provider transcripts. A crash never
/// implicitly authorizes a new paid attempt at the next launch.
@MainActor
final class AgentHistory {
    let directory: URL?
    private let writer = DispatchQueue(label: "azel.agent.history", qos: .utility)
    private(set) var records: [UUID: AgentRecord] = [:]
    private(set) var agentsByParent: [String: [UUID: [DesktopAgent]]] = [:]
    private(set) var children: Set<String> = []

    init(directory: URL?) {
        self.directory = directory
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), var record = try? JSONDecoder().decode(AgentRecord.self, from: data) else { continue }
            if !record.finished {
                for index in record.slots.indices where record.slots[index].status.active || record.slots[index].status == .reserved {
                    record.slots[index].status = record.slots[index].wasAssigned ? .interrupted : .unused
                }
            }
            index(record)
        }
    }

    private func index(_ record: AgentRecord) {
        records[record.id] = record
        agentsByParent[record.parent, default: [:]][record.id] = record.agents
        for slot in record.slots {
            for thread in slot.previousThreads ?? [] { children.insert("\(slot.harness.rawValue)/\(thread)") }
            if let thread = slot.thread { children.insert("\(slot.harness.rawValue)/\(thread)") }
        }
    }

    func save(_ record: AgentRecord, report: @escaping @MainActor (String) -> Void) {
        index(record)
        // A default plan reserves slots for every message. Only runs that used one are worth keeping.
        guard let directory, record.slots.contains(where: \.wasAssigned) else { return }
        writer.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let file = directory.appendingPathComponent(record.id.uuidString + ".json")
                try JSONEncoder().encode(record).write(to: file, options: .atomic)
            } catch {
                Task { @MainActor in report("Couldn’t save subagent history. \(error.localizedDescription)") }
            }
        }
    }

    func flush() { writer.sync {} }
}
