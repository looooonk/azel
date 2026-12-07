import SwiftUI

struct TranscriptReadingID: Hashable {
    let message: String
    /// The message's separately parsed run of blocks; see `TranscriptSegments`.
    var segment = 0
    let block: Int
}

struct TranscriptReadingAnchors: PreferenceKey {
    static let defaultValue: [TranscriptReadingID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [TranscriptReadingID: Anchor<CGRect>], nextValue: () -> [TranscriptReadingID: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, next in next }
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
              let nearest = Self.nearest(in: frames.filter { $0.value.intersects(viewport) }, to: viewport) else { return nil }
        let rect = nearest.frame
        let point = min(rect.maxY, max(rect.minY, viewport.midY))
        id = nearest.id
        blockFraction = (point - rect.minY) / rect.height
        viewportFraction = (point - viewport.minY) / viewport.height
    }

    /// The block in `frames` nearest the middle of `viewport`, and the shorter of two equally near.
    static func nearest(in frames: [TranscriptReadingID: CGRect], to viewport: CGRect) -> (id: TranscriptReadingID, frame: CGRect)? {
        let center = viewport.midY
        func distance(_ rect: CGRect) -> CGFloat { max(rect.minY - center, center - rect.maxY, 0) }
        return frames.lazy.filter { $0.value.height > 0 }
            .min { (distance($0.value), $0.value.height) < (distance($1.value), $1.value.height) }
            .map { ($0.key, $0.value) }
    }

    func delta(frames: [TranscriptReadingID: CGRect], viewport: CGRect) -> CGFloat? {
        guard let rect = frames[id] else { return nil }
        return rect.minY + blockFraction * rect.height - (viewport.minY + viewportFraction * viewport.height)
    }
}
