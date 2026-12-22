import SwiftUI

extension EnvironmentValues {
    @Entry var streamingReplyID: String? = nil
}

/// Finishing a link, heading or code fence can take a few lines back
/// out of the current reply. Let the next words fill that space instead
/// of pulling the whole conversation down and immediately back up.
struct StreamingReplyLayout: Layout {
    let replyID: String?
    let textSize: CGFloat

    struct Cache {
        var replyID: String?
        var textSize: CGFloat = 0
        var placed = CGSize.zero
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    // Keep the last placed height across updates to the streaming text.
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        var size = subviews[0].sizeThatFits(proposal)
        guard let replyID, replyID == cache.replyID,
              textSize == cache.textSize, size.width == cache.placed.width else { return size }
        // Large replacements and reflows must not leave a screen of blank space.
        if cache.placed.height - size.height <= 5 * textSize {
            size.height = max(size.height, cache.placed.height)
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        // Only committed placements count. SwiftUI can measure several
        // speculative widths before choosing the one the reader sees.
        cache = Cache(replyID: replyID, textSize: textSize, placed: bounds.size)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
