import Foundation

typealias JSONObject = [String: Any]

enum Harness: String, CaseIterable, Identifiable, Codable {
    case codex, claude, antigravity
    var id: Self { self }
    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .antigravity: "Antigravity"
        }
    }
    /// The harness after this one, returning to the first after the last.
    var next: Harness {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
    /// The limit ID of the subscription-wide usage bucket the harness reports. Other IDs are model-specific.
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
        case .claude, .antigravity: ["Ask for approval", "Accept edits", "Approve for me", "Full Access"]
        }
    }
    /// Whether Azel's desktop server runs the harness, rather than Codex's app-server.
    var bridged: Bool { self != .codex }
}

struct DesktopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct DesktopSession: Identifiable, Equatable {
    let id: String
    let threadID: String
    var title: String
    let preview: String
    var active: Bool
    let cwd: String
    let harness: Harness
    let legacyHistory: Bool
    let listedPromptAt: Date?
    var updatedAt: Date
    var projectID: String?

    init?(_ data: JSONObject, harness: Harness) {
        guard let threadID = data["id"] as? String, !threadID.isEmpty else { return nil }
        id = "\(harness.rawValue)/\(threadID)"
        self.threadID = threadID
        self.harness = harness
        cwd = data["cwd"] as? String ?? ""
        preview = data["preview"] as? String ?? ""
        active = (data["status"] as? JSONObject)?["type"] as? String == "active"
        title = Self.firstLine(data["name"] as? String) ?? Self.firstLine(preview) ?? "New chat"
        legacyHistory = data["historyMode"] as? String == "legacy"
        let recency = data["recencyAt"] as? NSNumber
        // Antigravity reports general activity as recency. Only its messages can date a prompt.
        listedPromptAt = harness == .antigravity ? nil : recency.map { Date(timeIntervalSince1970: $0.doubleValue) }
        let time = recency ?? (data["updatedAt"] as? NSNumber)
        updatedAt = Date(timeIntervalSince1970: time?.doubleValue ?? 0)
    }

    /// A pasted message can start with blank lines and contain a long document.
    /// Stop after its title instead of splitting the entire preview.
    static func firstLine(_ value: String?) -> String? {
        guard let value else { return nil }
        let line = value.drop(while: \.isWhitespace).prefix { !$0.isNewline }
        return line.isEmpty ? nil : line.trimmingCharacters(in: .whitespaces)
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
    /// Original mixed input, including attachment and mention blocks hidden by presentation.
    var originalInput: QueuedMessage?
    var finishedTurnID: String? {
        guard role == .separator, id.hasSuffix("-separator") else { return nil }
        return String(id.dropLast("-separator".count))
    }
    var hasImageOutput: Bool { assets.contains { $0.mime.hasPrefix("image/") } }
}

struct ApprovalPrompt: Identifiable {
    let id: String
    enum Source { case server(id: Any, method: String), assistant(itemID: String) }
    let source: Source
    let harness: Harness
    let threadID: String
    let title: String
    let detail: String
    let choices: [String]
    let form: QuestionForm?
    let requestedPermissions: JSONObject
    var review: AgentApproval?
}
