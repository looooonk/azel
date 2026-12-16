import CoreGraphics

/// Distant turns share one SwiftUI view. Keep their offsets sorted so a
/// scrollbar drag can land inside a spacer without expanding every turn.
struct TranscriptSpacer: Equatable {
    struct Slot: Equatable {
        let id: String
        let offset: CGFloat
        let height: CGFloat
        var bottom: CGFloat { offset + height }
    }

    private(set) var slots: [Slot] = []
    var height: CGFloat { slots.last?.bottom ?? 0 }

    mutating func append(_ id: String, height: CGFloat, spacing: CGFloat) {
        let offset = slots.last.map { $0.bottom + spacing } ?? 0
        slots.append(Slot(id: id, offset: offset, height: height))
    }

    func overlapping(_ range: ClosedRange<CGFloat>) -> ArraySlice<Slot> {
        var lower = 0, upper = slots.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if slots[middle].bottom < range.lowerBound { lower = middle + 1 }
            else { upper = middle }
        }
        return slots[lower...].prefix { $0.offset <= range.upperBound }
    }
}

/// Geometry for a single layout. The common case (reading or streaming
/// within the laid-out rows) only needs the small dictionary of real views.
struct TranscriptFrames: Equatable {
    struct Space: Equatable {
        let frame: CGRect
        let spacer: TranscriptSpacer

        // The leading spacer may temporarily absorb differences between
        // estimated and measured heights. Keep jumps and bookmarks in sync.
        private var scale: CGFloat {
            spacer.height > 0 && frame.height > 0 ? frame.height / spacer.height : 1
        }

        func overlapping(_ range: ClosedRange<CGFloat>) -> ArraySlice<TranscriptSpacer.Slot> {
            let factor = scale
            let start = (range.lowerBound - frame.minY) / factor
            let end = (range.upperBound - frame.minY) / factor
            return spacer.overlapping(start...end)
        }

        func rect(_ slot: TranscriptSpacer.Slot) -> CGRect {
            CGRect(x: frame.minX, y: frame.minY + slot.offset * scale, width: frame.width, height: slot.height * scale)
        }
    }

    var rows: [TranscriptReadingID: CGRect] = [:]
    var spaces: [TranscriptReadingID: Space] = [:]

    /// Rows for reading and reflow, including a jump into unmeasured history.
    func around(_ viewport: CGRect) -> [TranscriptReadingID: CGRect] {
        var frames = rows
        for (id, space) in spaces where space.frame.intersects(viewport) {
            for slot in space.overlapping(viewport.minY...viewport.maxY) {
                frames[TranscriptReadingID(message: slot.id, segment: id.segment, block: id.block)] = space.rect(slot)
            }
        }
        return frames
    }

    subscript(id: TranscriptReadingID) -> CGRect? {
        if let frame = rows[id] { return frame }
        // A bookmark may have moved offscreen when the window changed size.
        guard id.isSlot else { return nil }
        for (key, space) in spaces where key.segment == id.segment {
            if let slot = space.spacer.slots.first(where: { $0.id == id.message }) { return space.rect(slot) }
        }
        return nil
    }
}
