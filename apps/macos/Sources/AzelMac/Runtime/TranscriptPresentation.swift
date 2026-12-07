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

    private static let browserComplete = #/::browser-complete\{title="(?:\\.|[^"\\])*"\}/#

    /// The reply as the transcript shows it, without desktop control messages.
    ///
    /// A streaming reply also waits for the first word of a heading, list item or quote it has begun.
    /// Drawn alone, the marker takes a line of another height, so the conversation would move twice.
    static func assistantText(_ text: String, streaming: Bool) -> String {
        let visible = withoutDirectives(text, streaming: streaming)
        return streaming ? withoutPendingMarker(visible) : visible
    }

    /// Browser completion is a desktop control message. Keep literal examples
    /// inside code fences and leave other colon-prefixed prose alone.
    private static func withoutDirectives(_ text: String, streaming: Bool) -> String {
        let prefix = "::browser-complete{"
        // Every streamed update shows every reply again, so most must return before splitting into lines.
        guard text.containsBytes("::browser-complete{") || (streaming && mayEnd(text, inPrefixOf: prefix)) else { return text }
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
                if trimmed.hasPrefix(prefix), trimmed.wholeMatch(of: browserComplete) != nil { continue }
                if streaming, index == lines.count - 1, !trimmed.isEmpty,
                   prefix.hasPrefix(trimmed) || (trimmed.hasPrefix(prefix) && !trimmed.contains("}")) { continue }
            }
            result.append(line)
        }
        guard result.count != lines.count else { return text }
        return result.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    private static let bareMarker = #/[ \t]*(?:#{1,6}|[-*+>]|[0-9]{1,9}[.)])[ \t]*/#

    /// `text` without a last line that holds only the marker of a heading, list item or quote.
    private static func withoutPendingMarker(_ text: String) -> String {
        // A marker is a few characters long, so only the end of a long reply needs a look.
        let tail = text.utf8.suffix(16)
        let start: String.Index
        if let newline = tail.lastIndex(of: 0x0A) { start = text.utf8.index(after: newline) }
        else if tail.startIndex == text.startIndex { start = text.startIndex }
        else { return text }
        guard text[start...].wholeMatch(of: bareMarker) != nil else { return text }
        var kept = text[..<start]
        while kept.last?.isNewline == true { kept.removeLast() }
        return String(kept)
    }

    /// Whether the last line of `text`, without surrounding spaces, is the start of `directive`.
    private static func mayEnd(_ text: String, inPrefixOf directive: String) -> Bool {
        // Scalars, as `components(separatedBy:)` splits a CRLF that a `Character` would keep whole.
        let scalars = text.unicodeScalars
        let start = scalars.lastIndex(of: "\n").map(scalars.index(after:)) ?? scalars.startIndex
        let last = String(scalars[start...]).trimmingCharacters(in: .whitespaces)
        return !last.isEmpty && directive.hasPrefix(last)
    }
}
