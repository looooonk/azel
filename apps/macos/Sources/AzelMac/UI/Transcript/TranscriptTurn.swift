import Foundation

/// A turn of the conversation, or one part of it.
///
/// Copies share one content object, so a turn kept from the previous update compares equal at once. On each
/// streamed update SwiftUI and the transcript window compare every turn of the chat, and copying each turn's end
/// and comparing its messages took over half the update in a long chat.
struct TranscriptTurn: Identifiable, Equatable {
    /// Height caches can identify these exact contents without retaining old messages after a refresh.
    final class Revision: Equatable, Sendable {
        static func == (lhs: Revision, rhs: Revision) -> Bool { lhs === rhs }
    }

    private final class Content: Sendable {
        let revision = Revision()
        let id: String
        let messages: [ChatMessage]
        let ending: ChatMessage?
        /// Whether `ending` is set, which reading `ending` would copy the message to learn.
        let ended: Bool
        let finalReply: String?

        init(id: String, messages: [ChatMessage], ending: ChatMessage?, finalReply: String?) {
            self.id = id
            self.messages = messages
            self.ending = ending
            ended = ending != nil
            self.finalReply = finalReply
        }
    }

    private let content: Content

    /// Kept with the content, since SwiftUI reads it for every turn on each update, and reading it from the first
    /// message copied it.
    var id: String { content.id }
    var revision: Revision { content.revision }
    var messages: [ChatMessage] { content.messages }
    /// The end of the turn, on its last part.
    var ending: ChatMessage? { content.ending }
    /// Whether this part holds the end of its turn.
    var ended: Bool { content.ended }
    /// The reply that finished the turn, which an earlier part holds when the turn ends on a request.
    var finalReply: String? { content.finalReply }

    init(messages: [ChatMessage], ending: ChatMessage?, finalReply: String?) {
        content = Content(id: messages.first?.id ?? ending?.id ?? "", messages: messages, ending: ending,
                          finalReply: finalReply)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content === rhs.content || (lhs.id == rhs.id && lhs.messages == rhs.messages && lhs.ending == rhs.ending
                                        && lhs.finalReply == rhs.finalReply)
    }

    /// Splits `items` into turns, keeping each of `previous` that has not changed.
    ///
    /// A kept turn shares its storage, so SwiftUI finds it unchanged at once and skips its rows. Comparing
    /// every message of a long chat on each streamed update otherwise took most of the update.
    ///
    /// The turns up to a separator split from the items before it alone, so while those items stay the same, so do
    /// their turns. Only the items after the last such run of turns split again, where splitting every item of a
    /// long chat took a fifth of each streamed update.
    static func partition(_ items: [ChatMessage], splittingAtRequests split: Bool = false, reusing previous: [Self]) -> [Self] {
        var turns: [Self] = [], start = 0
        while let last = previous[turns.count...].firstIndex(where: \.ended),
              let end = end(of: previous[turns.count...last], in: items, from: start) {
            turns += previous[turns.count...last]
            start = end
        }
        let kept = turns.count
        turns += partition(Array(items[start...]), splittingAtRequests: split)
        for index in turns.indices.dropFirst(kept) where index < previous.count && previous[index] == turns[index] {
            turns[index] = previous[index]
        }
        return turns
    }

    /// The index after the items `turns` hold if `items` holds them from `start`, or nil if it does not.
    private static func end(of turns: ArraySlice<Self>, in items: [ChatMessage], from start: Int) -> Int? {
        var index = start
        for turn in turns {
            let messages = turn.messages
            guard items.count - index > messages.count else { return nil }
            for offset in messages.indices where items[index + offset] != messages[offset] { return nil }
            index += messages.count
            if turn.ended {
                guard items[index] == turn.ending else { return nil }
                index += 1
            }
        }
        return index
    }

    /// With `split`, divide unfolded turns at requests and into runs that lay out together.
    /// A finished turn owns a single disclosure, including every mid-turn steer.
    ///
    /// A long task the user steered holds hundreds of rows, and one an agent worked on for hours, thousands.
    /// Split, only the parts near the viewport lay out, and only the last part changes as it streams.
    static func partition(_ items: [ChatMessage], splittingAtRequests split: Bool = false) -> [Self] {
        var turns: [Self] = [], current: [ChatMessage] = []
        func append(_ messages: ArraySlice<ChatMessage>, ending: ChatMessage?, reply: String?) {
            let part = Self(messages: Array(messages), ending: ending, finalReply: reply)
            let runs = split && part.fold == nil ? TranscriptRow.runs(part.messages, splitProgress: true) : []
            guard runs.count > 1 else { turns.append(part); return }
            for run in runs {
                turns.append(Self(messages: Array(part.messages[run]), ending: run == runs.last ? ending : nil, finalReply: reply))
            }
        }
        func close(_ ending: ChatMessage?) {
            let reply = ending == nil ? nil : current.last { $0.role == .assistant }?.id
            var start = current.startIndex
            if split, ending?.reportsWorkDuration != true || reply == nil {
                for index in current.indices.dropFirst() where current[index].role == .user {
                    append(current[start..<index], ending: nil, reply: reply)
                    start = index
                }
            }
            append(current[start...], ending: ending, reply: reply)
            current = []
        }
        for item in items {
            if item.role == .separator { close(item) } else { current.append(item) }
        }
        if !current.isEmpty { close(nil) }
        return turns
    }

    var isProgress: Bool {
        guard !ended, messages.count > 1, messages.first?.role == .tool,
              messages.last?.role == .assistant else { return false }
        let spans = TranscriptRow.spans(messages)
        return spans.count == 2
    }

    /// Where a finished turn folds its work into one line above its final reply: the work runs from `work`
    /// up to the reply at `reply`.
    var fold: (work: Int, reply: Int)? {
        guard let end = ending, end.reportsWorkDuration,
              let reply = messages.lastIndex(where: { $0.role == .assistant }) else { return nil }
        let work = (messages.firstIndex { $0.role == .user }).map { $0 + 1 } ?? 0
        return work <= reply ? (work, reply) : nil
    }
}

extension ChatMessage {
    private static let durationPrefix = "Took "

    /// Whether this separator's label starts with the turn's duration, as `turnEnding` labels a completed turn.
    var reportsWorkDuration: Bool { text.hasPrefix(Self.durationPrefix) }

    /// How long the turn took, from the label of a separator that `reportsWorkDuration`.
    var workDuration: String {
        text.dropFirst(Self.durationPrefix.count).prefix { $0 != "·" }.trimmingCharacters(in: .whitespaces)
    }
}

enum TranscriptRow: Identifiable, Equatable {
    case message(ChatMessage)
    case activity([ChatMessage])

    var id: String {
        switch self {
        case .message(let item): item.id
        case .activity(let calls): calls[0].id
        }
    }

    static func group(_ messages: [ChatMessage]) -> [Self] {
        spans(messages).map { span in
            messages[span.lowerBound].role == .tool ? .activity(Array(messages[span])) : .message(messages[span.lowerBound])
        }
    }

    /// The index ranges of `messages` that each show as one row: a message, or a run of tool calls.
    static func spans(_ messages: [ChatMessage]) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var start = 0
        for index in messages.indices.dropFirst() {
            let message = messages[index], previous = messages[index - 1]
            // A rendered image gallery or an agent lifecycle event interrupts the raw
            // tool sequence. Adjacent photos and same-phase agent updates each share a row.
            let joins = message.role == .tool && previous.role == .tool && previous.isAgentUpdate == message.isAgentUpdate &&
                previous.hasImageOutput == message.hasImageOutput && (!message.isAgentUpdate || message.title == previous.title)
            if !joins {
                spans.append(start..<index)
                start = index
            }
        }
        if !messages.isEmpty { spans.append(start..<messages.count) }
        return spans
    }

    /// The most a run of rows costs to lay out before the next row starts another, in units of a collapsed tool row.
    static let runCost = 12

    /// The index ranges of `messages` that lay out together: whole rows, gathered until they cost `runCost`.
    ///
    /// Where each run ends depends only on the rows before it, so as the last row grows while it streams,
    /// every earlier run keeps its rows and its identity.
    static func runs(_ messages: [ChatMessage], splitProgress: Bool = false) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0, cost = 0
        for span in spans(messages) {
            if cost >= runCost {
                runs.append(start..<span.lowerBound)
                start = span.lowerBound
                cost = 0
            }
            let message = messages[span.lowerBound]
            // In a running task, break after a progress note so the next
            // tool group and its note can enter the viewport together.
            if splitProgress, message.role == .assistant, span.lowerBound > start,
               messages[span.lowerBound - 1].role == .tool {
                cost = runCost
            } else {
                // Prose costs most to lay out: it is parsed, and its paragraphs are typeset.
                cost += message.role == .tool || message.role == .separator ? 1 : 2 + message.text.utf8.count / 300
            }
        }
        if !messages.isEmpty { runs.append(start..<messages.count) }
        return runs
    }
}
