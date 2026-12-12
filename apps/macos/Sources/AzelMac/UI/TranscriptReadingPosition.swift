import SwiftUI

struct TranscriptReadingID: Hashable {
    let message: String
    /// The message's separately parsed run of blocks; see `TranscriptSegments`.
    var segment = 0
    let block: Int

    /// The place of a turn, or of a part of one, that the transcript lays out or holds room for as a whole.
    static func slot(_ id: String) -> Self { Self(message: id, block: -1) }
    /// The place of a run of a turn's unfolded work, which lays out or holds room the same way inside its turn.
    static func work(_ id: String) -> Self { Self(message: id, segment: 1, block: -1) }
    /// The place of a run of a tool group's call rows, which lays out or holds room the same way inside its turn.
    static func calls(_ id: String) -> Self { Self(message: id, segment: 2, block: -1) }

    /// Whether this is the place of a turn, a part of one, or a run of its work, rather than a block of text.
    var isSlot: Bool { block == -1 }
}

/// A whole group of distant turns shares a single spacer and geometry lookup.
/// Expand its offsets back into individual slots so jumps can land inside it.
struct TranscriptReadingAnchor {
    let bounds: Anchor<CGRect>
    var slots: [(id: String, height: CGFloat)] = []
}

struct TranscriptReadingAnchors: PreferenceKey {
    typealias Value = [TranscriptReadingID: TranscriptReadingAnchor]
    static let defaultValue: Value = [:]

    static func reduce(value: inout Value, nextValue: () -> Value) {
        value.merge(nextValue()) { _, next in next }
    }

    static func frames(_ anchors: Value, in geometry: GeometryProxy) -> [TranscriptReadingID: CGRect] {
        var result: [TranscriptReadingID: CGRect] = [:]
        result.reserveCapacity(anchors.values.reduce(0) { $0 + max(1, $1.slots.count) })
        for (id, anchor) in anchors {
            var frame = geometry[anchor.bounds]
            if anchor.slots.isEmpty { result[id] = frame }
            for slot in anchor.slots {
                frame.size.height = slot.height
                result[.slot(slot.id)] = frame
                frame.origin.y += slot.height + TranscriptRows.turnSpacing
            }
        }
        return result
    }
}

private enum TranscriptMessageKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var transcriptMessageID: String? {
        get { self[TranscriptMessageKey.self] }
        set { self[TranscriptMessageKey.self] = newValue }
    }
}

/// Remember the point inside the reader's paragraph and its height in the viewport.
/// Both are measured from the top, independently of AppKit's document orientation.
struct TranscriptReadingPosition {
    var id: TranscriptReadingID
    var blockFraction: CGFloat
    var viewportFraction: CGFloat

    init?(frames: [TranscriptReadingID: CGRect], viewport: CGRect) {
        guard viewport.height > 0,
              let nearest = Self.nearest(in: frames, to: viewport, including: { _, frame in frame.intersects(viewport) }) else { return nil }
        let rect = nearest.frame
        let point = min(rect.maxY, max(rect.minY, viewport.midY))
        id = nearest.id
        blockFraction = (point - rect.minY) / rect.height
        viewportFraction = (point - viewport.minY) / viewport.height
    }

    /// The block in `frames` nearest the middle of `viewport`, and the shorter of two equally near.
    static func nearest(in frames: [TranscriptReadingID: CGRect], to viewport: CGRect,
                        including: (TranscriptReadingID, CGRect) -> Bool = { _, _ in true })
        -> (id: TranscriptReadingID, frame: CGRect)? {
        let center = viewport.midY
        var best: (id: TranscriptReadingID, frame: CGRect)?
        var score = (CGFloat.infinity, CGFloat.infinity)
        for (id, frame) in frames where frame.height > 0 {
            let candidate = (max(frame.minY - center, center - frame.maxY, 0), frame.height)
            guard candidate < score, including(id, frame) else { continue }
            best = (id, frame)
            score = candidate
        }
        return best
    }

    func delta(frames: [TranscriptReadingID: CGRect], viewport: CGRect) -> CGFloat? {
        guard let rect = frames[id] else { return nil }
        return rect.minY + blockFraction * rect.height - (viewport.minY + viewportFraction * viewport.height)
    }
}
