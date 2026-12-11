import Foundation
import Observation

struct QuestionOption: Identifiable {
    let label: String
    let detail: String
    var id: String { label }
}

struct AgentQuestion: Identifiable {
    let id: String
    let title: String
    let options: [QuestionOption]
    var allowsText = true
    var isSecret = false
    var multiSelect = false

    init?(request: JSONObject, harness: Harness) {
        guard let id = request["id"] as? String, let title = request["question"] as? String else { return nil }
        self.id = id
        self.title = title
        options = (request["options"] as? [JSONObject] ?? []).compactMap { raw in
            guard let label = raw["label"] as? String else { return nil }
            return QuestionOption(label: label, detail: raw["description"] as? String ?? "")
        }
        allowsText = options.isEmpty || request["isOther"] as? Bool == true
        isSecret = request["isSecret"] as? Bool == true
        multiSelect = harness == .claude && id.hasPrefix("claude-multi:")
    }

    init?(async raw: JSONObject, index: Int) {
        guard let title = raw["title"] as? String, !title.isEmpty else { return nil }
        id = String(index)
        self.title = title
        options = (raw["options"] as? [String] ?? []).map { QuestionOption(label: $0, detail: "") }
    }
}

/// Each pending prompt owns its draft so changing chats preserves partially answered questions.
@Observable
final class QuestionForm {
    let questions: [AgentQuestion]
    var index = 0
    private var choices: [String: Set<String>] = [:]
    private var notes: [String: String] = [:]

    init?(_ questions: [AgentQuestion], preselectFirst: Bool = false) {
        guard !questions.isEmpty else { return nil }
        self.questions = questions
        if preselectFirst {
            for question in questions {
                if let first = question.options.first { choices[question.id] = [first.label] }
            }
        }
    }

    var current: AgentQuestion { questions[index] }
    var note: String {
        get { notes[current.id] ?? "" }
        set {
            notes[current.id] = newValue
            if !current.multiSelect, !newValue.isEmpty { choices[current.id] = [] }
        }
    }

    func select(_ label: String) {
        if current.multiSelect {
            if choices[current.id, default: []].remove(label) == nil { choices[current.id, default: []].insert(label) }
        } else {
            choices[current.id] = [label]
            notes[current.id] = nil
        }
    }

    func selected(_ label: String) -> Bool { choices[current.id]?.contains(label) == true }

    func answers(for question: AgentQuestion) -> [String] {
        var values = question.options.map(\.label).filter { choices[question.id]?.contains($0) == true }
        if let text = notes[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { values.append(text) }
        return values
    }

    /// Codex expects one tagged user input per answer, keyed by tool call and question position.
    func reply(to itemID: String) throws -> [JSONObject] {
        try questions.enumerated().map { index, question in
            let answer = answers(for: question).joined(separator: ", ")
            let key = try JSONSerialization.data(withJSONObject: ["request_user_input_async", itemID, index], options: [.withoutEscapingSlashes])
            // Match the Codex contextual fragment's byte limits, including its fallback for oversized IDs.
            var prefix = question.title.utf8.prefix(512)
            while String(bytes: prefix, encoding: .utf8) == nil { prefix = prefix.dropLast() }
            let title = String(decoding: prefix, as: UTF8.self).replacingOccurrences(of: "[\\r\\n]", with: " ", options: .regularExpression)
            let text: String
            if key.count <= 512 {
                let entry = ["questionItemId": String(decoding: key, as: UTF8.self), "question": title, "answer": answer]
                let body = try JSONEncoder().encode([entry])
                text = "<send_user_message_question_reply>\n" + String(decoding: body, as: UTF8.self) + "\n</send_user_message_question_reply>"
            } else {
                text = "> " + title + "\n\n" + answer
            }
            return ["type": "text", "text": text, "text_elements": [] as [Any]]
        }
    }
}

extension DesktopStore {
    func receiveQuestions(in item: JSONObject, thread: String, state: ThreadViewState, harness: Harness) {
        guard harness == .codex, item["type"] as? String == "agentMessage",
              let id = item["id"] as? String, let raw = item["questions"] as? [JSONObject],
              !state.seenQuestions.contains(id) else { return }
        let questions = raw.enumerated().compactMap { AgentQuestion(async: $0.element, index: $0.offset) }
        guard questions.count == raw.count, let form = QuestionForm(questions, preselectFirst: true) else { return }
        state.seenQuestions.insert(id)
        approvals.append(ApprovalPrompt(id: "question/\(harness.rawValue)/\(thread)/\(id)", source: .assistant(itemID: id),
                                        harness: harness, threadID: thread, title: "Question from \(harness.title)", detail: "",
                                        choices: ["decline", "submit"], form: form, requestedPermissions: [:]))
    }
}
