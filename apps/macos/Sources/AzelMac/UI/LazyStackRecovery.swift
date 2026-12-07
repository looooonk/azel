import AppKit

/// Brings a lazy stack's rows back into view after a scroll lands wholly past their real end.
///
/// Past the rows a `LazyVStack` has laid out, its height is an estimate from the rows it has measured, so short rows
/// after a tall one leave the document too long. A scroll that lands wholly past the real end, as dragging the
/// scroller or pressing End can, shows no rows, and SwiftUI then lays out none: the view stays blank until the
/// reader scrolls back. With the end of the rows it last laid out back in view, SwiftUI lays out the rows after
/// them, which corrects its estimate.
@MainActor
final class LazyStackRecovery {
    /// The rows SwiftUI lays out now.
    private var frames: [CGRect] = []
    /// Where the rows SwiftUI last laid out end. Kept while it lays out none.
    private var end: CGFloat?

    /// Records the rows SwiftUI lays out now.
    /// - Parameter frames: Their frames, in the coordinates of a flipped view that fills the stack.
    func record(_ frames: some Sequence<CGRect>) {
        self.frames = Array(frames)
        if let end = self.frames.lazy.map(\.maxY).max() { self.end = end }
    }

    /// Lays out the view where it scrolled, then backs up until it shows rows, a few viewports at most.
    /// - Parameters:
    ///   - probe: The flipped view filling the stack whose coordinates the recorded frames are in.
    ///   - scroll: The scroll view showing the stack.
    /// - Returns: Whether it moved.
    @discardableResult
    func reveal(from probe: NSView, in scroll: NSScrollView) -> Bool {
        scroll.window?.contentView?.layoutSubtreeIfNeeded()
        var moves = 0
        while moves < 8, backUp(from: probe, in: scroll) { moves += 1 }
        return moves > 0
    }

    /// Backs up toward the laid-out rows, if the viewport shows none of them, and lays out the view there.
    /// - Parameters:
    ///   - probe: The flipped view filling the stack whose coordinates the recorded frames are in.
    ///   - scroll: The scroll view showing the stack.
    /// - Returns: Whether it moved.
    func backUp(from probe: NSView, in scroll: NSScrollView) -> Bool {
        let clip = scroll.contentView
        let viewport = probe.convert(clip.bounds, from: clip)
        guard let end, !frames.contains(where: { $0.intersects(viewport) }) else { return false }
        // A viewport up instead, if a new estimate has since moved those rows out of reach.
        let top = end < viewport.minY ? end - viewport.height / 2 : viewport.minY - viewport.height
        var back = clip.bounds
        back.origin.y += (clip.isFlipped ? 1 : -1) * (top - viewport.minY)
        let origin = clip.constrainBoundsRect(back).origin
        guard abs(origin.y - clip.bounds.origin.y) > 0.5 else { return false }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        scroll.window?.contentView?.layoutSubtreeIfNeeded()
        return true
    }
}
