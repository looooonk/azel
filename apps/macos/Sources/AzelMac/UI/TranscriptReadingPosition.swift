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
        let center = viewport.midY
        let visible = frames.filter { $0.value.height > 0 && $0.value.intersects(viewport) }
        func distance(_ rect: CGRect) -> CGFloat { max(rect.minY - center, center - rect.maxY, 0) }
        guard viewport.height > 0, let nearest = visible.min(by: {
            (distance($0.value), $0.value.height) < (distance($1.value), $1.value.height)
        }) else { return nil }
        let rect = nearest.value
        let point = min(rect.maxY, max(rect.minY, center))
        id = nearest.key
        blockFraction = (point - rect.minY) / rect.height
        viewportFraction = (point - viewport.minY) / viewport.height
    }

    func delta(frames: [TranscriptReadingID: CGRect], viewport: CGRect) -> CGFloat? {
        guard let rect = frames[id] else { return nil }
        return rect.minY + blockFraction * rect.height - (viewport.minY + viewportFraction * viewport.height)
    }
}
