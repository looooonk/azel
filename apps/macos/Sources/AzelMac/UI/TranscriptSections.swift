import SwiftUI

/// One entry per nearby turn and one spacer per consecutive run of distant
/// turns. Preserve the individual offsets inside each spacer for jumps.
struct TranscriptSections {
    enum Entry: Identifiable, Equatable {
        enum ID: Hashable {
            case spacer(String)
            case turn(String)
            case finished(Int)
            case progress(Int)
        }

        case spacer(TranscriptSpacer)
        case turn(ID, TranscriptTurn)

        static func == (left: Entry, right: Entry) -> Bool {
            switch (left, right) {
            case (.spacer(let a), .spacer(let b)): a == b
            case (.turn(let a, let first), .turn(let b, let second)): a == b && first.revision === second.revision
            default: false
            }
        }

        var id: ID {
            switch self {
            case .spacer(let space): .spacer(space.slots[0].id)
            case .turn(let id, _): id
            }
        }
    }

    private struct Slots {
        var keys: [String: Int] = [:]
        var next = 0

        func leaving(_ visible: Set<String>) -> [Int] {
            keys.compactMap { id, key in visible.contains(id) ? nil : key }
        }

        mutating func assign(_ id: String, spare: inout [Int]) -> Int {
            if let key = keys[id] { return key }
            if let key = spare.popLast() { return key }
            defer { next += 1 }
            return next
        }
    }

    private var finished = Slots()
    private var progress = Slots()
    private var previous: Set<String> = []

    func canReuse(_ turn: String) -> Bool { finished.keys[turn] != nil || progress.keys[turn] != nil }

    /// Match departing rows with arrivals of the same shape. Keep a live row's
    /// original identity until it leaves, including when a new tool starts.
    mutating func update(_ turns: ArraySlice<TranscriptTurn>, standIns: [CGFloat?], visible: Set<String>) -> [Entry] {
        // When caching a prefix, the owner adds the live turn separately.
        let liveID = turns.count == standIns.count ? turns.last?.id : nil
        var spare = finished.leaving(visible), notes = progress.leaving(visible)
        var current: [String: Int] = [:], currentNotes: [String: Int] = [:]
        var entries: [Entry] = []
        var spacer = TranscriptSpacer()
        for (turn, height) in zip(turns, standIns) {
            if let height {
                spacer.append(turn.id, height: height, spacing: TranscriptRows.turnSpacing)
                continue
            }
            if !spacer.slots.isEmpty {
                entries.append(.spacer(spacer))
                spacer = TranscriptSpacer()
            }
            if turn.fold != nil {
                let key = finished.assign(turn.id, spare: &spare)
                current[turn.id] = key
                entries.append(.turn(.finished(key), turn))
            } else if turn.id != liveID,
                      !previous.contains(turn.id) || progress.keys[turn.id] != nil,
                      turn.isProgress {
                let key = progress.assign(turn.id, spare: &notes)
                currentNotes[turn.id] = key
                entries.append(.turn(.progress(key), turn))
            } else {
                entries.append(.turn(.turn(turn.id), turn))
            }
        }
        if !spacer.slots.isEmpty { entries.append(.spacer(spacer)) }
        finished.keys = current
        progress.keys = currentNotes
        previous = visible
        return entries
    }
}

extension TranscriptSections {
    /// While the last reply streams, every other turn and spacer can stay
    /// exactly where it was. Store revision tokens, not offscreen messages.
    struct Prefix {
        let latestID: String
        let layout: TranscriptWindow.Layout
        let near: Set<String>
        let revisions: [TranscriptTurn.Revision]
        let entries: [Entry]

        func matches(_ turns: [TranscriptTurn]) -> Bool {
            guard turns.count == revisions.count + 1 else { return false }
            return revisions.indices.allSatisfy { turns[$0].revision === revisions[$0] }
        }
    }
}
