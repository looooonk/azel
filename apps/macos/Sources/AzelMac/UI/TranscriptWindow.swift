import AppKit
import SwiftUI

/// Chooses which turns of the transcript to lay out, and how much room to leave for the rest.
///
/// A lazy stack guesses the height of rows it has yet to lay out from those it has, and guesses again whenever
/// those change, by thousands of points in a long chat. The document then grew and shrank under the reader,
/// threw them back down as they scrolled up, and moved the scroller's knob away from the pointer. Laying out every
/// row instead took seconds to open a long chat, and again on every resize. The transcript lays out the turns near
/// the viewport, and leaves each other turn the height it had when it was last laid out, or an estimate until it
/// has been. The document's height then changes only as a turn first lays out, and only by its own estimate's error.
@MainActor @Observable final class TranscriptWindow {
    /// What the height of a turn depends on besides its messages.
    struct Layout: Equatable {
        /// The width of the column the turns lay out in, without its padding.
        var width: CGFloat
        var textSize: CGFloat
        var typeface: ConversationTypeface
        var expandedTools: Bool
    }

    /// The turns, and runs of rows inside them, near the viewport when it last moved.
    private var near: Set<String> = []
    /// The newest turn when `near` was chosen. Turns after it arrived since, and lay out until the viewport next moves.
    private var newest: String?
    /// The turns and runs of rows that had a place in the transcript when `near` was chosen.
    @ObservationIgnored private var placed: Set<String> = []
    /// The turns the transcript lays out now. They stay laid out until they are far from the viewport.
    @ObservationIgnored private var laidOut: Set<String> = []
    /// The runs of rows the transcript lays out now, which also stay until they are far from the viewport.
    @ObservationIgnored private var laidOutRuns: Set<String> = []
    /// Whether the viewport is yet to be placed among the turns, as when a chat opens.
    @ObservationIgnored private var opening = true
    @ObservationIgnored private var measured: [String: (layout: Layout, height: CGFloat)] = [:]
    @ObservationIgnored private var estimated: [String: (turn: TranscriptTurn, layout: Layout, height: CGFloat)] = [:]
    @ObservationIgnored private var estimatedWork: [String: (messages: [ChatMessage], layout: Layout, height: CGFloat)] = [:]

    /// The height of the viewport the transcript shows in, or zero until it is known.
    @ObservationIgnored var viewportHeight: CGFloat = 0
    /// The laid-out height that the newest turns fill before the viewport has been placed: the viewport and the
    /// reach above it, which the window keeps laid out at the end. Filling a fixed 3000 points laid out rows no
    /// reader saw, and took a third of the time to open a long chat in a small window.
    private var openingHeight: CGFloat { viewportHeight > 0 ? viewportHeight + Self.reach(viewportHeight) : 3000 }
    /// The height of rows that lay out at once below the line they unfold from. The line is in the viewport, so
    /// the rows within its height include all that unfold into view, and the rest lay out once the viewport is next
    /// placed among them.
    private var unfolding: CGFloat { viewportHeight > 0 ? viewportHeight : 1500 }
    /// The space between the rows of a turn's unfolded work.
    static let workSpacing: CGFloat = 8

    /// How far beyond a viewport of `height` the turns near it lie, so they lay out before they scroll into view.
    static func reach(_ height: CGFloat) -> CGFloat { max(height, 600) }

    /// The height each turn not to lay out holds in its place.
    /// - Parameters:
    ///   - turns: The transcript's turns, oldest first.
    ///   - layout: The layout the turns are in now.
    /// - Returns: The heights of the turns not to lay out, by turn identifier.
    func standIns(for turns: [TranscriptTurn], in layout: Layout) -> [String: CGFloat] {
        var standIns: [String: CGFloat] = [:]
        var laidOut = Set<String>()
        if let newest, let index = turns.lastIndex(where: { $0.id == newest }) {
            opening = false
            for (offset, turn) in turns.enumerated() {
                if offset > index || near.contains(turn.id) { laidOut.insert(turn.id) }
                else { standIns[turn.id] = height(of: turn, in: layout) }
            }
        } else {
            // A chat opens at its end.
            opening = true
            var filled: CGFloat = 0
            for turn in turns.reversed() {
                let height = height(of: turn, in: layout)
                if filled < openingHeight { laidOut.insert(turn.id); filled += height } else { standIns[turn.id] = height }
            }
        }
        self.laidOut = laidOut
        return standIns
    }

    /// Records the height a turn or run of rows has laid out at, to hold in its place once it no longer lays out.
    func record(_ id: String, height: CGFloat, in layout: Layout) {
        measured[id] = (layout, height)
    }

    /// The height a run of rows inside a turn holds in its place, or nil if it lays out.
    ///
    /// A run lays out near the viewport. One yet to be placed lays out if it starts within reach of the line its
    /// rows unfold from, so the rows that unfold into view draw in the same frame, or if it streamed in after a run
    /// that was placed, as new turns do. The turns a chat opens with lay out whole, since the viewport opens at
    /// their end.
    /// - Parameters:
    ///   - id: The run's identifier, distinct from every turn's and every other run's.
    ///   - offset: How far below the line its rows unfold from the run is estimated to start.
    ///   - previous: The identifier of the run before it, if any.
    ///   - height: The height the run holds in its place.
    func standIn(forRun id: String, startingAt offset: CGFloat, after previous: String? = nil,
                 height: () -> CGFloat) -> CGFloat? {
        // Reading `near` first keeps the run observing it, so it lays out once the viewport is placed.
        if near.contains(id) || opening
            || (!placed.contains(id) && (offset < unfolding || previous.map(placed.contains) == true)) {
            laidOutRuns.insert(id)
            return nil
        }
        laidOutRuns.remove(id)
        return height()
    }

    /// The height of a run of a turn's unfolded work, as last laid out or else estimated.
    func height(ofWork messages: [ChatMessage], in layout: Layout) -> CGFloat {
        let id = messages[0].id
        if let known = measured[id], known.layout == layout { return known.height }
        if let known = estimatedWork[id], known.layout == layout, known.messages == messages { return known.height }
        let height = TranscriptEstimate(layout).height(ofWork: messages)
        estimatedWork[id] = (messages, layout, height)
        return height
    }

    /// The height of a run of a tool group's call rows, as last laid out or else estimated.
    /// - Parameters:
    ///   - id: The run's identifier.
    ///   - count: The number of calls in the run.
    ///   - layout: The layout the turns are in now.
    func height(ofCalls id: String, count: Int, in layout: Layout) -> CGFloat {
        if let known = measured[id], known.layout == layout { return known.height }
        return TranscriptEstimate.height(ofCalls: count)
    }

    /// Whether the turn or run of rows with `id` lays out now.
    func isLaidOut(_ id: String) -> Bool { laidOut.contains(id) || laidOutRuns.contains(id) }

    /// Lays out `near` and any turns after `newest`.
    /// - Parameters:
    ///   - near: The turns and runs of rows near the viewport.
    ///   - newest: The newest turn.
    ///   - placed: Every turn and run of rows the transcript places now, near or not.
    func move(near: Set<String>, newest: String?, placed: Set<String>) {
        self.placed = placed
        if near != self.near { self.near = near }
        if newest != self.newest { self.newest = newest }
    }

    private func height(of turn: TranscriptTurn, in layout: Layout) -> CGFloat {
        if let known = measured[turn.id], known.layout == layout { return known.height }
        if let known = estimated[turn.id], known.layout == layout, known.turn == turn { return known.height }
        let height = TranscriptEstimate(layout).height(of: turn)
        estimated[turn.id] = (turn, layout, height)
        return height
    }
}

private enum TranscriptWindowKey: EnvironmentKey {
    static let defaultValue: TranscriptWindow? = nil
}

extension EnvironmentValues {
    /// The window that chooses which transcript turns lay out. Without one, every turn does.
    var transcriptWindow: TranscriptWindow? {
        get { self[TranscriptWindowKey.self] }
        set { self[TranscriptWindowKey.self] = newValue }
    }
}

/// Estimates how tall a turn lays out from the length of its text, following the layout of `TurnRows`.
@MainActor struct TranscriptEstimate {
    private let layout: TranscriptWindow.Layout
    /// The distance between the baselines of wrapped lines of prose.
    private let pitch: CGFloat
    /// The average width of a character of prose.
    private let advance: CGFloat
    private let blockSpacing: CGFloat
    private let listGap: CGFloat

    private static let rowSpacing: CGFloat = 18
    private static let calloutLine: CGFloat = 16
    private static let toolRow: CGFloat = 22
    private static let separator: CGFloat = 14

    init(_ layout: TranscriptWindow.Layout) {
        self.layout = layout
        let font = layout.typeface.appKitFont(size: layout.textSize)
        pitch = layout.textSize * 23 / 15
        advance = Self.advance(of: font)
        blockSpacing = layout.textSize * 0.45
        listGap = 0.4 * max(0, pitch - font.capHeight)
    }

    /// - Returns: The height the turn's rows take, with the spacing between them.
    func height(of turn: TranscriptTurn) -> CGFloat {
        let messages = turn.messages
        var rows: [CGFloat]
        if let (workStart, lastReply) = turn.fold {
            // The turn's work folds into one line above its reply.
            rows = self.rows(Array(messages.prefix(workStart)), finalReply: turn.finalReply)
            rows.append(Self.calloutLine + 8 + reply(messages[lastReply], last: true))
            rows += self.rows(Array(messages.dropFirst(lastReply + 1)), finalReply: turn.finalReply)
            rows.append(Self.separator)
        } else {
            rows = self.rows(messages, finalReply: turn.finalReply)
            if turn.ending != nil { rows.append(Self.separator) }
        }
        return rows.reduce(0, +) + Self.rowSpacing * CGFloat(max(0, rows.count - 1))
    }

    /// - Returns: The height a run of `count` of a tool group's call rows takes, with the spacing between them.
    static func height(ofCalls count: Int) -> CGFloat {
        CGFloat(count) * toolRow - ToolGroup.callSpacing
    }

    /// - Returns: The height a run of a turn's unfolded work takes, with the spacing between its rows.
    func height(ofWork messages: [ChatMessage]) -> CGFloat {
        let rows = self.rows(messages, finalReply: nil)
        return rows.reduce(0, +) + TranscriptWindow.workSpacing * CGFloat(max(0, rows.count - 1))
    }

    private func rows(_ messages: [ChatMessage], finalReply: String?) -> [CGFloat] {
        TranscriptRow.group(messages).map { row in
            switch row {
            case .activity(let calls):
                let open = layout.expandedTools || calls.allSatisfy(\.hasImageOutput)
                return Self.toolRow + (open ? CGFloat(calls.count) * Self.toolRow : 0)
            case .message(let message):
                switch message.role {
                case .user: return request(message)
                case .assistant: return reply(message, last: message.id == finalReply)
                case .separator: return Self.separator
                case .system: return lines(message.text.count, width: layout.width, advance: advance * 0.8) * Self.calloutLine
                case .tool: return 0
                }
            }
        }
    }

    private func request(_ message: ChatMessage) -> CGFloat {
        // The bubble leaves 40 points beside it, holds at most 520, and pads its text by 16 on each side.
        let width = min(520, layout.width - 40) - 32
        var height: CGFloat = 0
        if !message.text.isEmpty {
            // Text past 220 points folds under a Show more line. The bubble pads it by 10 above and below,
            // and the line with its time below overlaps it by 10.
            let text = markdown(message.text, width: width, preserveLineBreaks: true)
            height += 20 + min(text, 220) + (text > 220 ? 5 + Self.calloutLine : 0) - 10 + Self.calloutLine
        }
        if message.assets.contains(where: { $0.mime.hasPrefix("image/") }) { height += 108 }
        if message.assets.contains(where: { !$0.mime.hasPrefix("image/") }) { height += 58 }
        return height
    }

    private func reply(_ message: ChatMessage, last: Bool) -> CGFloat {
        markdown(message.text, width: layout.width, preserveLineBreaks: false) + (last && !message.text.isEmpty ? 8 + 23 : 0)
    }

    private enum Line { case text, item, heading, table }

    /// Follows the block structure of Markdown closely enough to count its lines, without parsing it.
    private func markdown(_ text: String, width: CGFloat, preserveLineBreaks: Bool) -> CGFloat {
        let spacing = preserveLineBreaks ? layout.textSize * 0.85 : blockSpacing
        var height: CGFloat = 0, blocks = 0
        var code: Int?, previous: Line?
        // The characters of the paragraph or list item being read, and the width it wraps in.
        var paragraph = 0, paragraphWidth = width
        func close() {
            if paragraph > 0 { height += lines(paragraph, width: paragraphWidth, advance: advance) * pitch }
            paragraph = 0
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let content = line.drop { $0 == " " || $0 == "\t" }
            if content.hasPrefix("```") || content.hasPrefix("~~~") {
                close()
                previous = nil
                if let lines = code { height += codeBlock(lines); code = nil } else { blocks += 1; code = 0 }
                continue
            }
            if let lines = code { code = lines + 1; continue }
            guard !content.isEmpty else { close(); previous = nil; continue }
            let kind: Line = content.hasPrefix("#") ? .heading : content.hasPrefix("|") ? .table
                : Self.isListItem(content) ? .item : .text
            // The lines of a paragraph or list item join, unless the text keeps its line breaks.
            if kind == .text, !preserveLineBreaks, previous == .text || previous == .item {
                paragraph += content.count + 1
                continue
            }
            close()
            if kind != previous || kind == .heading { blocks += 1 } else if kind == .item { height += listGap }
            switch kind {
            case .heading: height += pitch * 1.4
            case .table: if !content.contains("---") { height += row(content, width: width) }
            case .item: paragraph = content.count; paragraphWidth = width - 27
            case .text: paragraph = content.count; paragraphWidth = width
            }
            previous = kind
        }
        close()
        if let lines = code { height += codeBlock(lines) }
        return height + spacing * CGFloat(max(0, blocks - 1))
    }

    /// Code sits under a header with its language and a copy button, all inset by 11.
    private func codeBlock(_ lines: Int) -> CGFloat {
        22 + 21 + 7 + CGFloat(max(1, lines)) * max(11, layout.textSize - 2) * 1.25
    }

    /// A table row wraps each cell in its column, which the estimate takes as an equal share of the width.
    private func row(_ line: Substring, width: CGFloat) -> CGFloat {
        let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
        let column = (width - 18 * CGFloat(max(0, cells.count - 1))) / CGFloat(max(1, cells.count))
        let tallest = cells.map { lines($0.trimmingCharacters(in: .whitespaces).count, width: column, advance: advance) }.max() ?? 1
        return tallest * pitch + 16
    }

    private func lines(_ characters: Int, width: CGFloat, advance: CGFloat) -> CGFloat {
        // Wrapping at word boundaries leaves part of each line empty.
        max(1, (CGFloat(characters) * advance * 1.08 / max(width, 1)).rounded(.up))
    }

    private static func isListItem(_ line: Substring) -> Bool {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return true }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        return !digits.isEmpty && (line.dropFirst(digits.count).hasPrefix(". ") || line.dropFirst(digits.count).hasPrefix(") "))
    }

    private static var advances: [NSFont: CGFloat] = [:]

    private static func advance(of font: NSFont) -> CGFloat {
        if let known = advances[font] { return known }
        let sample = "The change keeps each row in place, so the reader sees what they scrolled to. It runs in 12 ms." as NSString
        let advance = sample.size(withAttributes: [.font: font]).width / CGFloat(sample.length)
        advances[font] = advance
        return advance
    }
}
