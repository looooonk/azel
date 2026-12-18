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
        var expandedImages = true
    }

    struct Measurement: Equatable {
        let id: String
        let revision: TranscriptTurn.Revision?
        let layout: Layout
        let height: CGFloat
        var rowCount: Int?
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
    @ObservationIgnored private var measured: [String: Measurement] = [:]
    /// The turns and runs of work estimated so far, by identifier, with their shapes and latest estimates.
    @ObservationIgnored private var estimated: [String: Estimate] = [:]
    @ObservationIgnored private var estimator: TranscriptEstimate?
    @ObservationIgnored var disclosures: [TranscriptDisclosure.Key: Bool] = [:]

    private(set) var bookmark: TranscriptStack.Bookmark?
    @ObservationIgnored private(set) var sections = TranscriptSections()
    @ObservationIgnored private var prefix: TranscriptSections.Prefix?

    /// The height of the viewport the transcript shows in, or zero until it is known.
    @ObservationIgnored var viewportHeight: CGFloat = 0
    let opensAtTop: Bool

    init(opensAtTop: Bool = false) { self.opensAtTop = opensAtTop }
    /// The viewport and the full buffer beside it, for refreshes and document previews.
    private var openingHeight: CGFloat { viewportHeight > 0 ? viewportHeight + Self.reach(viewportHeight) : 3000 }

    /// Give a newly opened chat the same margin as a steady scroll. Once
    /// its end is on screen, fill the rest of the buffer from measured rows.
    private var initialTurnHeight: CGFloat {
        guard !opensAtTop, viewportHeight > 0 else { return openingHeight }
        return viewportHeight + Self.reach(viewportHeight) / 2
    }

    /// The height of rows that lay out at once below the line they unfold from. The line is in the viewport, so
    /// the rows within its height include all that unfold into view, and the rest lay out once the viewport is next
    /// placed among them.
    private var unfolding: CGFloat { viewportHeight > 0 ? viewportHeight : 1500 }
    /// The space between the rows of a turn's unfolded work.
    static let workSpacing: CGFloat = 8

    /// How far beyond a viewport of `height` the turns near it lie, so they lay out before they scroll into view.
    static func reach(_ height: CGFloat) -> CGFloat { max(height, 600) }

    func entries(for turns: [TranscriptTurn], in layout: Layout) -> [TranscriptSections.Entry] {
        // A settled window stays put while the newest reply streams, even
        // if the reader is far above it. Isolate its spacer so changing its
        // height never copies the slots for the intervening history.
        guard turns.count > 32, let live = turns.last, !live.ended, newest == live.id else {
            prefix = nil
            let heights = standIns(for: turns, in: layout)
            return sections.update(turns[...], standIns: heights, visible: laidOut)
        }
        var entries: [TranscriptSections.Entry]
        if let prefix, prefix.latestID == live.id, prefix.layout == layout,
           prefix.near == near, prefix.matches(turns) {
            entries = prefix.entries
        } else {
            let heights = standIns(for: turns, in: layout)
            entries = sections.update(turns.dropLast(), standIns: heights, visible: laidOut)
            prefix = .init(latestID: live.id, layout: layout, near: near, revisions: turns.dropLast().map(\.revision),
                           entries: entries)
        }

        if near.contains(live.id) {
            entries.append(.turn(.turn(live.id), live))
        } else {
            var spacer = TranscriptSpacer()
            spacer.append(live.id, height: height(of: live, in: layout), spacing: TranscriptRows.turnSpacing)
            entries.append(.spacer(spacer))
        }
        return entries
    }

    /// The height each turn not to lay out holds in its place.
    /// - Parameters:
    ///   - turns: The transcript's turns, oldest first.
    ///   - layout: The layout the turns are in now.
    /// - Returns: Each turn's reserved height, or nil for a real row.
    ///   Both passes walk the turns in order, so no ID lookup is required.
    func standIns(for turns: [TranscriptTurn], in layout: Layout) -> [CGFloat?] {
        var standIns = [CGFloat?](repeating: nil, count: turns.count)
        var laidOut = Set<String>()
        if let newest, let index = turns.lastIndex(where: { $0.id == newest }) {
            opening = false
            // A refresh may append hundreds of turns at once. Keep the reader's
            // current rows and fill just the opening window at the new end.
            var filled: CGFloat = 0
            for offset in turns.indices.reversed() {
                let turn = turns[offset]
                if near.contains(turn.id) {
                    laidOut.insert(turn.id)
                } else if offset > index && filled < openingHeight && !opensAtTop {
                    laidOut.insert(turn.id)
                    filled += height(of: turn, in: layout)
                } else {
                    standIns[offset] = height(of: turn, in: layout)
                }
            }
        } else {
            opening = !opensAtTop
            var filled: CGFloat = 0
            let target = initialTurnHeight
            for offset in turns.indices {
                let index = opensAtTop ? offset : turns.count - 1 - offset
                let turn = turns[index]
                let height = height(of: turn, in: layout)
                if filled < target { laidOut.insert(turn.id); filled += height } else { standIns[index] = height }
            }
        }
        self.laidOut = laidOut
        return standIns
    }

    /// Records the height a turn or run of rows has laid out at, to hold in its place once it no longer lays out.
    func record(_ measurement: Measurement) {
        let id = measurement.id
        if measurement.revision != nil, !isLaidOut(id) { prefix = nil }
        measured[id] = measurement
        // The shape can be rebuilt if the width changes. Its input may still
        // hold a large tool result or the previous version of a streamed reply.
        estimated.removeValue(forKey: id)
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

    /// Keep one viewport at either edge ready for Home and End. Fill the
    /// opening edge's overscan until the first scroll position is known.
    /// During a live scroll with an established bookmark, the outer turn
    /// buffer already leads the reader. Avoid preparing a second screen
    /// of tables and text in a reply that has just entered that buffer.
    func standIn(forMarkdown id: String, offset: CGFloat, opposite: CGFloat, estimated: CGFloat, count: Int, selected: Bool,
                 in layout: Layout) -> CGFloat? {
        if near.contains(id) || selected || min(offset, opposite) < viewportHeight
            || (!placed.contains(id) && bookmark == nil && offset < openingHeight) {
            laidOutRuns.insert(id)
            return nil
        }
        laidOutRuns.remove(id)
        if let known = measured[id], known.rowCount == count, known.layout == layout { return known.height }
        return estimated
    }

    // When a history starts with a tool or assistant, the first work row and
    // its parent turn share a message ID. They still have different heights.
    static func workID(_ firstMessage: String) -> String { "\u{0}work:" + firstMessage }

    func height(ofWork messages: [ChatMessage], revision: TranscriptTurn.Revision, in layout: Layout) -> CGFloat {
        height(id: Self.workID(messages[0].id), revision: revision, in: layout) { .init(work: messages) }
    }

    /// The height of a run of a tool group's call rows, as last laid out or else estimated.
    /// - Parameters:
    ///   - id: The run's identifier.
    ///   - count: The number of calls in the run.
    ///   - layout: The layout the turns are in now.
    func height(ofCalls id: String, count: Int, in layout: Layout) -> CGFloat {
        if let known = measured[id], known.rowCount == count, known.layout == layout { return known.height }
        return TranscriptEstimate.height(ofCalls: count)
    }

    /// Whether the turn or run of rows with `id` lays out now.
    func isLaidOut(_ id: String) -> Bool { laidOut.contains(id) || laidOutRuns.contains(id) }

    /// Lays out `near` and any turns after `newest`.
    /// - Parameters:
    ///   - near: The turns and runs of rows near the viewport.
    ///   - newest: The newest turn.
    ///   - placed: Individual slots in the layout, including nested runs of work.
    ///   - bookmark: An on-screen turn to hold when the window changes during a live scroll.
    func move(near: Set<String>, newest: String?, placed: Set<String>, bookmark: TranscriptStack.Bookmark? = nil) {
        // Releasing a bookmark restores the spacer to its unadjusted height
        // even when the live scroll ends without bringing in another row.
        if near != self.near || bookmark == nil {
            if self.bookmark != bookmark { self.bookmark = bookmark }
        }
        self.placed = placed
        if near != self.near { self.near = near }
        if newest != self.newest { self.newest = newest }
    }

    private func height(of turn: TranscriptTurn, in layout: Layout) -> CGFloat {
        height(id: turn.id, revision: turn.revision, in: layout) { .init(turn) }
    }

    /// Work only unfolds for finished turns. Key both measurements and estimates
    /// by that revision so a refresh cannot reuse stale heights or retain old tools.
    private func height(id: String, revision: TranscriptTurn.Revision, in layout: Layout,
                        shape: () -> TranscriptEstimate.Shape) -> CGFloat {
        if let known = measured[id], known.revision === revision, known.layout == layout { return known.height }
        return estimate(revision, in: layout, cache: &estimated[id], shape: shape)
    }

    // Get the storage once. On resize, every cached row needs both a read and a write.
    private func estimate(_ revision: TranscriptTurn.Revision, in layout: Layout, cache: inout Estimate?,
                          shape: () -> TranscriptEstimate.Shape) -> CGFloat {
        if let cache, cache.revision === revision, cache.layout == layout { return cache.height }
        let known = cache.flatMap { $0.revision === revision ? $0.shape : nil } ?? shape()
        let estimator = estimator.flatMap { $0.layout == layout ? $0 : nil } ?? TranscriptEstimate(layout)
        self.estimator = estimator
        let height = estimator.height(of: known)
        cache = Estimate(revision: revision, shape: known, layout: layout, height: height)
        return height
    }

    private struct Estimate {
        let revision: TranscriptTurn.Revision
        let shape: TranscriptEstimate.Shape
        let layout: Layout
        let height: CGFloat
    }
}

extension View {
    /// A different turn or a resized column can have the very same height.
    /// Include both inputs so it still gets a measurement of its own.
    func recordHeight(of id: String, revision: TranscriptTurn.Revision? = nil, rowCount: Int? = nil,
                      layout: TranscriptWindow.Layout?, in window: TranscriptWindow?) -> some View {
        onGeometryChange(for: TranscriptWindow.Measurement?.self) { geometry in
            layout.map { .init(id: id, revision: revision, layout: $0, height: geometry.size.height, rowCount: rowCount) }
        } action: { measurement in
            if let measurement { window?.record(measurement) }
        }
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
    let layout: TranscriptWindow.Layout
    /// The distance between the baselines of wrapped lines of prose.
    private let pitch: CGFloat
    /// The average width of a character of prose.
    private let advance: CGFloat
    private let blockSpacing: CGFloat
    private let listGap: CGFloat

    fileprivate static let rowSpacing: CGFloat = 18
    fileprivate static let calloutLine: CGFloat = 16
    private static let toolRow: CGFloat = 22
    fileprivate static let separator: CGFloat = 14

    init(_ layout: TranscriptWindow.Layout) {
        self.layout = layout
        let font = layout.typeface.appKitFont(size: layout.textSize)
        pitch = layout.textSize * 23 / 15
        advance = Self.advance(of: font)
        blockSpacing = layout.textSize * 0.45
        listGap = 0.4 * max(0, pitch - font.capHeight)
    }

    /// - Returns: The height of rows of `shape`, with the spacing between them.
    func height(of shape: Shape) -> CGFloat {
        shape.rows.reduce(0) { $0 + height(of: $1) } + shape.spacing * CGFloat(max(0, shape.rows.count - 1))
    }

    /// - Returns: The height a run of `count` of a tool group's call rows takes, with the spacing between them.
    static func height(ofCalls count: Int) -> CGFloat {
        CGFloat(count) * toolRow - ToolGroup.callSpacing
    }

    private func height(of row: Row) -> CGFloat {
        switch row {
        case .fixed(let height): return height
        case .calls(let count, let images):
            let expanded = images ? layout.expandedImages : layout.expandedTools
            return Self.toolRow + (expanded ? CGFloat(count) * Self.toolRow : 0)
        case .request(let text, let images, let files):
            // The bubble leaves 40 points beside it, holds at most 520, and pads its text by 16 on each side.
            var height: CGFloat = 0
            if let text {
                // Text past 220 points folds under a Show more line. The bubble pads it by 10 above and below,
                // and the line with its time below overlaps it by 10.
                let tall = self.height(of: text, width: min(TranscriptMarkdown.requestWidth, layout.width - 40) - 32)
                height += 20 + min(tall, 220) + (tall > 220 ? 5 + Self.calloutLine : 0) - 10 + Self.calloutLine
            }
            return height + (images ? 108 : 0) + (files ? 58 : 0)
        case .reply(let text, let around): return self.height(of: text, width: layout.width) + around
        case .system(let characters): return lines(characters, width: layout.width, advance: advance * 0.8) * Self.calloutLine
        }
    }

    private func height(of text: Markdown, width: CGFloat) -> CGFloat {
        var height = CGFloat(text.headings) * pitch * 1.4 + CGFloat(text.listGaps) * listGap
        for characters in text.paragraphs { height += lines(characters, width: width, advance: advance) * pitch }
        // A list item wraps beside its marker.
        for characters in text.items { height += lines(characters, width: width - 27, advance: advance) * pitch }
        for cells in text.tableRows { height += row(cells, width: width) }
        for lines in text.codeBlocks { height += codeBlock(lines) }
        let spacing = text.preservesLineBreaks ? layout.textSize * 0.85 : blockSpacing
        return height + spacing * CGFloat(max(0, text.blocks - 1))
    }

    /// Code sits under a header with its language and a copy button, all inset by 11.
    private func codeBlock(_ lines: Int) -> CGFloat {
        22 + 21 + 7 + CGFloat(max(1, lines)) * max(11, layout.textSize - 2) * 1.25
    }

    /// A table row wraps each cell in its column, which the estimate takes as an equal share of the width.
    private func row(_ cells: [Int], width: CGFloat) -> CGFloat {
        let minimum = TranscriptTableLayout.minimumWidth(columns: cells.count, size: layout.textSize)
        let gaps = TranscriptTableLayout.spacing * CGFloat(max(0, cells.count - 1))
        let column = (max(minimum, width) - gaps) / CGFloat(max(1, cells.count))
        let tallest = cells.map { lines($0, width: column, advance: advance) }.max() ?? 1
        return tallest * pitch + 16
    }

    private func lines(_ characters: Int, width: CGFloat, advance: CGFloat) -> CGFloat {
        // Wrapping at word boundaries leaves part of each line empty.
        max(1, (CGFloat(characters) * advance * 1.08 / max(width, 1)).rounded(.up))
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

extension TranscriptEstimate {
    /// What the height of a turn or of a run of its work depends on besides the layout, read from its messages
    /// once. Reading them again for each width took a sixth of every frame of resizing a long chat.
    @MainActor struct Shape {
        fileprivate let rows: [Row]
        fileprivate let spacing: CGFloat

        init(_ turn: TranscriptTurn) {
            let messages = turn.messages
            var rows: [Row]
            if let (workStart, lastReply) = turn.fold {
                // The turn's work folds into one line above its reply.
                rows = Self.rows(messages[..<workStart], finalReply: turn.finalReply)
                let reply = messages[lastReply]
                rows.append(.reply(Markdown(reply.text), around: calloutLine + 8 + Row.signature(below: reply, last: true)))
                rows += Self.rows(messages[(lastReply + 1)...], finalReply: turn.finalReply)
                rows.append(.fixed(separator))
            } else {
                rows = Self.rows(messages[...], finalReply: turn.finalReply)
                if turn.ending != nil { rows.append(.fixed(separator)) }
            }
            self.rows = rows
            spacing = rowSpacing
        }

        /// The shape of a run of a turn's unfolded work.
        init(work messages: [ChatMessage]) {
            rows = Self.rows(messages[...], finalReply: nil)
            spacing = TranscriptWindow.workSpacing
        }

        private static func request(_ message: ChatMessage) -> Row {
            .request(message.text.isEmpty ? nil : Markdown(message.text, preservingLineBreaks: true),
                     images: message.assets.contains { $0.mime.hasPrefix("image/") },
                     files: message.assets.contains { !$0.mime.hasPrefix("image/") })
        }

        private static func rows(_ messages: ArraySlice<ChatMessage>, finalReply: String?) -> [Row] {
            guard !messages.isEmpty else { return [] }
            // Most folded turns have just the request above the work
            // summary. It cannot join a tool run.
            if messages.count == 1, let request = messages.first, request.role == .user {
                return [Self.request(request)]
            }
            return TranscriptRow.group(Array(messages)).map { row in
                switch row {
                case .activity(let calls): return .calls(calls.count, images: calls.allSatisfy(\.hasImageOutput))
                case .message(let message):
                    switch message.role {
                    case .user: return Self.request(message)
                    case .assistant:
                        return .reply(Markdown(message.text), around: Row.signature(below: message, last: message.id == finalReply))
                    case .separator: return .fixed(separator)
                    case .system: return .system(message.text.count)
                    case .tool: return .fixed(0)
                    }
                }
            }
        }
    }

    /// A row of a turn, as much of it as its height depends on.
    fileprivate enum Row {
        case fixed(CGFloat)
        /// A tool group's header over `count` calls, which open when tools expand or when every call shows an image.
        case calls(Int, images: Bool)
        /// A request, with any text, and whether it carries images or other files.
        case request(Markdown?, images: Bool, files: Bool)
        /// A reply, and the room its row adds around the text.
        case reply(Markdown, around: CGFloat)
        /// A system line of so many characters.
        case system(Int)

        /// The room below a turn's last reply for the line that signs it.
        static func signature(below reply: ChatMessage, last: Bool) -> CGFloat {
            last && !reply.text.isEmpty ? 8 + 23 : 0
        }
    }

    /// The blocks of a Markdown text that its height depends on, read closely enough to count its lines,
    /// without parsing it.
    fileprivate struct Markdown {
        private enum Line { case text, item, heading, table }

        let preservesLineBreaks: Bool
        /// The characters of each paragraph, and of each list item.
        private(set) var paragraphs: [Int] = [], items: [Int] = []
        private(set) var headings = 0
        /// The gaps between the items of a list.
        private(set) var listGaps = 0
        /// The characters of each cell of each table row.
        private(set) var tableRows: [[Int]] = []
        /// The lines of each code block.
        private(set) var codeBlocks: [Int] = []
        private(set) var blocks = 0

        init(_ text: String, preservingLineBreaks: Bool = false) {
            preservesLineBreaks = preservingLineBreaks
            var code: Int?, previous: Line?
            // The characters of the paragraph or list item being read.
            var paragraph = 0, inItem = false
            func close() {
                if paragraph > 0 { if inItem { items.append(paragraph) } else { paragraphs.append(paragraph) } }
                paragraph = 0
            }
            for (line, _) in MarkdownLines(text) {
                // Most lines are unindented prose. Check the first byte
                // before asking Swift to compare whole graphemes.
                let indented = line.utf8.first == UInt8(ascii: " ") || line.utf8.first == UInt8(ascii: "\t")
                let content = indented ? line.drop { $0 == " " || $0 == "\t" } : line
                let first = content.utf8.first
                if (first == UInt8(ascii: "`") && content.hasPrefix("```")) ||
                    (first == UInt8(ascii: "~") && content.hasPrefix("~~~")) {
                    close()
                    previous = nil
                    if let lines = code { codeBlocks.append(lines); code = nil } else { blocks += 1; code = 0 }
                    continue
                }
                if let lines = code { code = lines + 1; continue }
                guard let first else { close(); previous = nil; continue }
                let kind: Line
                switch first {
                case UInt8(ascii: "#"): kind = content.hasPrefix("#") ? .heading : .text
                case UInt8(ascii: "|"): kind = content.hasPrefix("|") ? .table : .text
                case UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "*"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                    kind = Self.isListItem(content) ? .item : .text
                default: kind = .text
                }
                // The lines of a paragraph or list item join, unless the text keeps its line breaks.
                if kind == .text, !preservingLineBreaks, previous == .text || previous == .item {
                    paragraph += content.count + 1
                    continue
                }
                close()
                if kind != previous || kind == .heading { blocks += 1 } else if kind == .item { listGaps += 1 }
                switch kind {
                case .heading: headings += 1
                case .table: if !content.contains("---") { tableRows.append(Self.cells(content)) }
                case .item: paragraph = content.count; inItem = true
                case .text: paragraph = content.count; inItem = false
                }
                previous = kind
            }
            close()
            if let lines = code { codeBlocks.append(lines) }
        }

        private static func cells(_ row: Substring) -> [Int] {
            row.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
                .map { $0.trimmingCharacters(in: .whitespaces).count }
        }

        private static func isListItem(_ line: Substring) -> Bool {
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return true }
            let digits = line.prefix { $0.isASCII && $0.isNumber }
            return !digits.isEmpty && (line.dropFirst(digits.count).hasPrefix(". ") || line.dropFirst(digits.count).hasPrefix(") "))
        }
    }
}
