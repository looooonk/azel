import Foundation

typealias JSONObject = [String: Any]

enum Harness: String, CaseIterable, Identifiable {
    case codex, claude
    var id: Self { self }
    var title: String { self == .codex ? "Codex" : "Claude Code" }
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
    let cwd: String
    let harness: Harness
    var updatedAt: Date
    var projectID: String?

    init?(_ data: JSONObject, harness: Harness) {
        guard let threadID = data["id"] as? String, !threadID.isEmpty else { return nil }
        self.threadID = threadID
        self.harness = harness
        cwd = data["cwd"] as? String ?? ""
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
    let members: Set<String>

    init?(_ data: JSONObject) {
        guard let id = data["id"] as? String, let name = data["name"] as? String else { return nil }
        self.id = id
        self.name = name
        roots = data["roots"] as? [String] ?? []
        color = data["color"] as? String ?? ""
        members = Set((data["members"] as? [JSONObject] ?? []).compactMap {
            guard let harness = $0["harness"] as? String, let thread = $0["threadId"] as? String else { return nil }
            return "\(harness)/\(thread)"
        })
    }
}

struct ModelChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let efforts: [String]
    let defaultEffort: String
    let isDefault: Bool

    init?(_ data: JSONObject) {
        guard let id = (data["model"] as? String) ?? (data["id"] as? String),
              data["hidden"] as? Bool != true else { return nil }
        self.id = id
        name = data["displayName"] as? String ?? id
        efforts = (data["supportedReasoningEfforts"] as? [JSONObject] ?? []).compactMap { $0["reasoningEffort"] as? String }
        defaultEffort = data["defaultReasoningEffort"] as? String ?? (efforts.contains("medium") ? "medium" : efforts.first ?? "")
        isDefault = data["isDefault"] as? Bool ?? false
    }
}

enum MessageRole: String { case user, assistant, tool, reasoning, system }

struct ChatMessage: Identifiable, Equatable {
    let id: String
    let role: MessageRole
    var text: String
    let title: String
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
