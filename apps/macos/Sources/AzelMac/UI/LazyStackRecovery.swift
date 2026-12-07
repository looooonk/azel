import AppKit
import SwiftUI

/// Brings a lazy stack's rows back into view after a scroll lands wholly past their real end.
///
/// Past the rows a `LazyVStack` has laid out, its height is an estimate from the rows it has measured, so short rows
/// after a tall one leave the document too long. A scroll that lands wholly past the real end, as dragging the
/// scroller or pressing End can, shows no rows, and SwiftUI then lays out none: the view stays blank until the
/// reader scrolls back. With the end of the rows it last laid out back in view, SwiftUI lays out the rows after
/// them, which corrects its estimate. A stack is blank only past its real end, so that end is where the reader
/// lands.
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

    /// Lays out the view where it scrolled and, if that shows no rows, scrolls to the end of the real ones.
    /// - Parameters:
    ///   - probe: The flipped view filling the stack whose coordinates the recorded frames are in.
    ///   - scroll: The scroll view showing the stack.
    /// - Returns: Whether it moved.
    @discardableResult
    func reveal(from probe: NSView, in scroll: NSScrollView) -> Bool {
        // Rows already laid out in view rule out a blank one without laying out again after every scroll.
        let clip = scroll.contentView
        let viewport = probe.convert(clip.bounds, from: clip)
        guard !frames.contains(where: { $0.intersects(viewport) }) else { return false }
        scroll.window?.contentView?.layoutSubtreeIfNeeded()
        guard backUp(from: probe, in: scroll) else { return false }
        scrollToEnd(from: probe, in: scroll)
        return true
    }

    /// Scrolls to the end of the document, checking that SwiftUI lays out rows there.
    /// - Parameters:
    ///   - probe: The flipped view filling the stack whose coordinates the recorded frames are in.
    ///   - scroll: The scroll view showing the stack.
    ///   - verifying: Whether to scroll past the laid-out rows and lay out what is there, which cannot happen
    ///     during layout. Without it, that scroll is left undone.
    /// - Returns: Whether the end is in view.
    @discardableResult
    func scrollToEnd(from probe: NSView, in scroll: NSScrollView, verifying: Bool = true) -> Bool {
        let clip = scroll.contentView
        for _ in 0..<8 {
            if verifying, backUp(from: probe, in: scroll) { continue }
            var target = clip.bounds
            target.origin.y = clip.isFlipped ? clip.documentRect.maxY - target.height : clip.documentRect.minY
            target.origin = clip.constrainBoundsRect(target).origin
            guard abs(target.origin.y - clip.bounds.origin.y) > 0.5 else { return true }
            if let laidOut = frames.lazy.map(\.maxY).max(), probe.convert(target, from: clip).minY < laidOut {
                move(scroll, to: target.origin)
                return true
            }
            guard verifying else { return false }
            move(scroll, to: target.origin)
            scroll.window?.contentView?.layoutSubtreeIfNeeded()
        }
        return false
    }

    /// Backs up toward the laid-out rows, if the viewport shows none of them, and lays out the view there.
    /// - Returns: Whether it moved.
    private func backUp(from probe: NSView, in scroll: NSScrollView) -> Bool {
        let clip = scroll.contentView
        let viewport = probe.convert(clip.bounds, from: clip)
        // Content around the stack, which records no rows, is not blank.
        guard let end, viewport.intersects(probe.bounds), !frames.contains(where: { $0.intersects(viewport) }) else { return false }
        // A viewport up instead, if a new estimate has since moved those rows out of reach.
        let top = end < viewport.minY ? end - viewport.height / 2 : viewport.minY - viewport.height
        var back = clip.bounds
        back.origin.y += (clip.isFlipped ? 1 : -1) * (top - viewport.minY)
        let origin = clip.constrainBoundsRect(back).origin
        guard abs(origin.y - clip.bounds.origin.y) > 0.5 else { return false }
        move(scroll, to: origin)
        scroll.window?.contentView?.layoutSubtreeIfNeeded()
        return true
    }

    private func move(_ scroll: NSScrollView, to origin: CGPoint) {
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

/// Brings a lazy stack's rows back after a scroll lands wholly past their real end. Place it in the stack's background.
struct LazyStackRows: NSViewRepresentable {
    /// The rows SwiftUI lays out now, in the stack's coordinates.
    let frames: [CGRect]

    func makeNSView(context: Context) -> LazyStackProbe { LazyStackProbe() }

    func updateNSView(_ view: LazyStackProbe, context: Context) { view.record(frames) }
}

/// A view filling a lazy stack that brings the stack's rows back after a scroll lands wholly past their real end.
///
/// Every scroll is checked once SwiftUI has laid out where it landed, a drag once the reader lets go, so the
/// stack never moves under the pointer.
class LazyStackProbe: NSView {
    private let recovery = LazyStackRecovery()
    private weak var scroll: NSScrollView?
    private var liveScrolling = false
    private var revealScheduled = false
    override var isFlipped: Bool { true }

    /// Records the rows SwiftUI lays out now.
    /// - Parameter frames: Their frames, in this view's coordinates.
    final func record(_ frames: some Sequence<CGRect>) { recovery.record(frames) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in self?.observe() }
    }

    private func observe() {
        let enclosing = enclosingScrollView
        guard scroll !== enclosing else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        scroll = enclosing
        guard let scroll else { return }
        scroll.contentView.postsBoundsChangedNotifications = true
        center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(beginScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(endScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    @objc private func viewportChanged() {
        if !liveScrolling { revealRows() }
    }
    @objc private func beginScroll() { liveScrolling = true }
    @objc private func endScroll() {
        liveScrolling = false
        revealRows()
    }

    private func revealRows() {
        guard !revealScheduled else { return }
        revealScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            revealScheduled = false
            guard !liveScrolling, let scroll else { return }
            recovery.reveal(from: self, in: scroll)
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }
}
