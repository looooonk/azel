import SwiftUI

/// One entry per nearby turn and one spacer per consecutive run of distant
/// turns. Preserve the individual offsets inside each spacer for jumps.
struct TranscriptSections {
    enum Entry: Identifiable {
        enum ID: Hashable {
            case spacer(String)
            case turn(String)
            case finished(Int)
        }

        case spacer(TranscriptSpacer)
        case turn(ID, TranscriptTurn)

        var id: ID {
            switch self {
            case .spacer(let space): .spacer(space.slots[0].id)
            case .turn(let id, _): id
            }
        }
    }

    private var keys: [String: Int] = [:]
    private var next = 0

    func canReuse(_ turn: String) -> Bool { keys[turn] != nil }

    /// The view for a completed turn leaving the window can display another
    /// completed turn in the same update. Reuse its native text layouts, never
    /// the identity of an active turn or an extra offscreen pool of views.
    mutating func update(_ turns: ArraySlice<TranscriptTurn>, standIns: [CGFloat?], visible: Set<String>) -> [Entry] {
        var spare = keys.compactMap { id, key in visible.contains(id) ? nil : key }
        var current: [String: Int] = [:]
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
            guard turn.fold != nil else {
                entries.append(.turn(.turn(turn.id), turn))
                continue
            }
            let key = keys[turn.id] ?? spare.popLast() ?? next
            if key == next { next += 1 }
            current[turn.id] = key
            entries.append(.turn(.finished(key), turn))
        }
        if !spacer.slots.isEmpty { entries.append(.spacer(spacer)) }
        keys = current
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
