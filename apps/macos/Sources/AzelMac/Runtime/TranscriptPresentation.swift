import Foundation

enum TranscriptPresentation {
    private struct QuestionReply: Decodable {
        let question: String
        let answer: String
    }

    static func userText(_ text: String) -> String {
        let open = "<send_user_message_question_reply>", close = "</send_user_message_question_reply>"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(open), trimmed.hasSuffix(close) else { return text }
        let json = trimmed.dropFirst(open.count).dropLast(close.count)
        guard let replies = try? JSONDecoder().decode([QuestionReply].self, from: Data(json.utf8)),
              !replies.isEmpty else { return text }
        return replies.map { reply in
            let quoted = reply.question.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
            return quoted + "\n\n" + reply.answer
        }.joined(separator: "\n\n")
    }

    /// Browser completion is a desktop control message. Keep literal examples
    /// inside code fences and leave other colon-prefixed prose alone.
    static func assistantText(_ text: String, streaming: Bool) -> String {
        let prefix = "::browser-complete{"
        guard text.containsBytes("::") || (streaming && text.hasSuffix(":")) else { return text }
        let lines = text.components(separatedBy: "\n")
        var result: [String] = []
        var fence: (Character, Int)?
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let first = trimmed.first, first == "`" || first == "~" {
                let run = trimmed.prefix { $0 == first }.count
                if let current = fence {
                    if first == current.0 && run >= current.1 && run == trimmed.count { fence = nil }
                } else if run >= 3 { fence = (first, run) }
            }
            if fence == nil, !line.hasPrefix("    "), !line.hasPrefix("\t") {
                if trimmed.wholeMatch(of: #/::browser-complete\{title="(?:\\.|[^"\\])*"\}/#) != nil { continue }
                if streaming, index == lines.count - 1, !trimmed.isEmpty,
                   prefix.hasPrefix(trimmed) || (trimmed.hasPrefix(prefix) && !trimmed.contains("}")) { continue }
            }
            result.append(line)
        }
        guard result.count != lines.count else { return text }
        return result.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }
}
