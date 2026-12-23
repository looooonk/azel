import Foundation

/// A draft allocation is consumed by one submission. Its rows resolve to
/// immutable slots before any parent or child is allowed to start.
struct AgentPlan: Equatable {
    enum Mode: String, CaseIterable { case automatic = "Default", disabled = "Disabled", selected = "Configured" }
    struct Row: Identifiable, Equatable {
        let id = UUID()
        var harness: Harness
        var model: String
        var effort: String
        var count = 1
    }

    static let limit = 16
    var mode = Mode.automatic
    var rows: [Row] = []
    var required = true
    var configuredCount: Int { rows.reduce(0) { $0 + $1.count } }
    var count: Int { mode == .selected ? configuredCount : 0 }

    func resolve(_ catalog: [Harness: [ModelChoice]], parent: ComposerChoices) throws -> [AgentSlot] {
        guard mode == .selected else { return [] }
        guard (1...Self.limit).contains(count), rows.allSatisfy({ $0.count > 0 }) else {
            throw DesktopError("Select between 1 and \(Self.limit) subagents.")
        }
        guard parent.effort != "ultracode" else { throw DesktopError("Choose a regular effort level for managed subagents.") }
        var slots: [AgentSlot] = []
        for row in rows {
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
    var task = ""
    var result = ""
    var status = Status.reserved
    var attempt = 0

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
        slots.filter { $0.status != .unused }.map { slot in
            DesktopAgent(id: key(slot), agentHarness: slot.harness, agentThread: slot.thread,
                         exchanges: mail.filter { $0.from == slot.id || $0.to == slot.id },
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
                    record.slots[index].status = .interrupted
                }
            }
            index(record)
        }
    }

    private func index(_ record: AgentRecord) {
        records[record.id] = record
        agentsByParent[record.parent, default: [:]][record.id] = record.agents
        for slot in record.slots {
            if let thread = slot.thread { children.insert("\(slot.harness.rawValue)/\(thread)") }
        }
    }

    func save(_ record: AgentRecord, report: @escaping @MainActor (String) -> Void) {
        index(record)
        guard let directory else { return }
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
