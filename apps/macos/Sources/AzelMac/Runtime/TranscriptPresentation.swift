import Foundation

enum TranscriptPresentation {
    static func compactDuration(seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds / 60 % 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }

    private struct QuestionReply: Decodable {
        let question: String
        let answer: String
    }

    static func userText(_ text: String) -> String {
        let open = "<send_user_message_question_reply>", close = "</send_user_message_question_reply>"
        guard text.containsBytes("<send_user_message_question_reply>") else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(open), trimmed.hasSuffix(close) else { return text }
        let json = trimmed.dropFirst(open.count).dropLast(close.count)
        guard let replies = try? JSONDecoder().decode([QuestionReply].self, from: Data(json.utf8)),
              !replies.isEmpty else { return text }
        return replies.map { reply in
            let lines = reply.question.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let quoted = lines.map { "> " + $0 }.joined(separator: "\n")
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
        return streaming ? withoutPendingMarker(StreamingMath.visible(visible)) : visible
    }

    /// Browser completion is a desktop control message. Keep literal examples
    /// inside code fences and leave other colon-prefixed prose alone.
    private static func withoutDirectives(_ text: String, streaming: Bool) -> String {
        let prefix = "::browser-complete{"
        // Every streamed update shows every reply again, so most must return before splitting into lines.
        guard text.containsBytes("::browser-complete{") || (streaming && mayEnd(text, inPrefixOf: prefix)) else { return text }
        // Keep the original separators, including CRLF, between visible lines.
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result = ""
        var keptFrom = text.startIndex
        var fence = TranscriptFence()
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            fence.read(trimmed)
            guard !fence.open, !line.hasPrefix("    "), !line.hasPrefix("\t") else { continue }
            let complete = trimmed.hasPrefix(prefix) && trimmed.wholeMatch(of: browserComplete) != nil
            let partial = streaming && index == lines.count - 1 && !trimmed.isEmpty
                && (prefix.hasPrefix(trimmed) || (trimmed.hasPrefix(prefix) && !trimmed.contains("}")))
            if complete || partial {
                result += text[keptFrom..<line.startIndex]
                keptFrom = line.endIndex == text.endIndex ? text.endIndex : text.index(after: line.endIndex)
            }
        }
        guard keptFrom != text.startIndex else { return text }
        result += text[keptFrom...]
        return result.trimmingCharacters(in: .newlines)
    }

    private static let bareMarker = #/[ \t]*(?:#{1,6}|[-*+>]|[0-9]{1,9}[.)])[ \t]*/#

    /// `text` without a last line that holds only the marker of a heading, list item or quote.
    private static func withoutPendingMarker(_ text: String) -> String {
        // A marker is a few characters long, so only the end of a long reply needs a look.
        let tail = text.utf8.suffix(16)
        let start: String.Index
        if let newline = tail.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) { start = text.utf8.index(after: newline) }
        else if tail.startIndex == text.startIndex { start = text.startIndex }
        else { return text }
        guard text[start...].wholeMatch(of: bareMarker) != nil else { return text }
        var kept = text[..<start]
        while kept.last?.isNewline == true { kept.removeLast() }
        return String(kept)
    }

    /// Whether the last line of `text`, without surrounding spaces, is the start of `directive`.
    private static func mayEnd(_ text: String, inPrefixOf directive: String) -> Bool {
        // Work back at most one directive plus surrounding whitespace.
        // Copying the entire final paragraph on every token was quadratic.
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let previous = scalars.index(before: end)
            if !CharacterSet.whitespaces.contains(scalars[previous]) { break }
            end = previous
        }
        var start = end
        for _ in 0..<directive.utf8.count where start > scalars.startIndex {
            let previous = scalars.index(before: start)
            let scalar = scalars[previous]
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { break }
            start = previous
        }
        guard start < end, scalars[start] == ":", directive.hasPrefix(String(scalars[start..<end])) else { return false }
        while start > scalars.startIndex {
            start = scalars.index(before: start)
            if CharacterSet.newlines.contains(scalars[start]) { return true }
            if !CharacterSet.whitespaces.contains(scalars[start]) { return false }
        }
        return true
    }
}

/// Tracks fenced examples while interpreting incomplete assistant Markdown.
struct TranscriptFence {
    private var marker: (character: Character, length: Int)?
    var open: Bool { marker != nil }

    mutating func read(_ trimmed: String) {
        guard let first = trimmed.first, first == "`" || first == "~" else { return }
        let run = trimmed.prefix { $0 == first }.count
        if let marker {
            if first == marker.character && run >= marker.length && run == trimmed.count { self.marker = nil }
        } else if run >= 3 {
            marker = (first, run)
        }
    }
}
