import Foundation

typealias JSONObject = [String: Any]

enum Harness: String, CaseIterable, Identifiable {
    case codex, claude, antigravity
    var id: Self { self }
    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .antigravity: "Antigravity"
        }
    }
    /// The limit ID of the harness's main usage bucket: the subscription-wide one, or Antigravity's Gemini models'.
    /// Other IDs are model-specific or, for Antigravity, other groups of models.
    var limitID: String {
        switch self {
        case .codex: "codex"
        case .claude: "claude-code"
        case .antigravity: "antigravity"
        }
    }
    /// The approval modes the composer offers, from most to least restrictive.
    var permissionModes: [String] {
        switch self {
        case .codex: ["Read only", "Ask for approval", "Approve for me", "Full Access"]
        case .claude: ["Ask for approval", "Accept edits", "Approve for me", "Full Access"]
        // Antigravity has no full-access mode.
        case .antigravity: ["Ask for approval", "Accept edits", "Approve for me"]
        }
    }
    /// Whether limits besides the main bucket are shown: Claude Code's per-model limits and Antigravity's other
    /// groups of models. Codex's model-specific quotas aren't.
    var showsOtherLimits: Bool { self != .codex }
    /// Whether the main bucket covers only some models, so its windows are named after them, e.g. "Gemini weekly limit".
    /// Antigravity meters each group of models separately.
    var namesMainLimits: Bool { self == .antigravity }
    /// Whether Azel's desktop server runs the harness, rather than Codex's app-server.
    var bridged: Bool { self != .codex }
}

struct DesktopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct DesktopSession: Identifiable, Equatable {
    var id: String { "\(harness.rawValue)/\(threadID)" }
    let threadID: String
    var title: String
    let preview: String
    var active: Bool
    let cwd: String
    let harness: Harness
    var updatedAt: Date
    var projectID: String?

    init?(_ data: JSONObject, harness: Harness) {
        guard let threadID = data["id"] as? String, !threadID.isEmpty else { return nil }
        self.threadID = threadID
        self.harness = harness
        cwd = data["cwd"] as? String ?? ""
        preview = data["preview"] as? String ?? ""
        active = (data["status"] as? JSONObject)?["type"] as? String == "active"
        let name = [data["name"], data["preview"]].compactMap { $0 as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        title = name?.components(separatedBy: .newlines).first ?? "New chat"
        let time = (data["recencyAt"] as? NSNumber) ?? (data["updatedAt"] as? NSNumber)
        updatedAt = Date(timeIntervalSince1970: time?.doubleValue ?? 0)
    }
}

struct DesktopProject: Identifiable, Equatable {
    let id: String
    let name: String
    let roots: [String]
    let color: String
    let icon: String?
    let members: Set<String>

    init?(_ data: JSONObject) {
        guard let id = data["id"] as? String, let name = data["name"] as? String else { return nil }
        self.id = id
        self.name = name
        roots = data["roots"] as? [String] ?? []
        color = data["color"] as? String ?? ""
        icon = data["icon"] as? String
        members = Set((data["members"] as? [JSONObject] ?? []).compactMap {
            guard let harness = $0["harness"] as? String, let thread = $0["threadId"] as? String else { return nil }
            return "\(harness)/\(thread)"
        })
    }
}

enum MessageRole: String { case user, assistant, tool, system, separator }

struct ChatMessage: Identifiable, Equatable {
    var id: String
    let role: MessageRole
    var text: String
    let title: String
    var toolKind: ToolKind = .other
    var assets: [TranscriptAsset] = []
    var toolStatus: String?
    var rawCommand: String?
    var toolArguments: String?
    var agents: [DesktopAgent] = []
    var sentAt: Date?
    var isAgentUpdate = false
    /// The ID this client gave a request it sent, which the runtime returns on the request's item.
    var clientID: String?
    var hasImageOutput: Bool { assets.contains { $0.mime.hasPrefix("image/") } }
}

struct ApprovalQuestion: Identifiable {
    let id: String
    let header: String
    let question: String
    let options: [String]
    let isSecret: Bool
}

struct ApprovalPrompt: Identifiable {
    let id: String
    let method: String
    let wireID: Any
    let harness: Harness
    let threadID: String?
    let title: String
    let detail: String
    let choices: [String]
    let questions: [ApprovalQuestion]
    let requestedPermissions: JSONObject
}
