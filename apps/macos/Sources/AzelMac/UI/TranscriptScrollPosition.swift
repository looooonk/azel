import AppKit
import SwiftUI

/// Keep the visible end aligned with the native document as lazy rows and streamed text acquire their final height.
struct TranscriptScrollPosition: NSViewRepresentable {
    @Binding var indicatorReady: Bool
    /// The width the native vertical scroller takes from the document when it shows.
    @Binding var gutter: CGFloat
    let loading: Bool
    @Binding var atBottom: Bool
    let follows: Bool
    /// Whether a turn is running. When it finishes, its work folds away above the reply.
    let working: Bool
    let jumpRequest: Int
    let folding: FoldingHold
    let width: CGFloat
    let frames: [TranscriptReadingID: CGRect]

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.folding = folding
        view.onSettled = indicatorReady || loading ? nil : { indicatorReady = true }
        if loading { view.settleTask?.cancel(); view.settleTask = nil }
        view.follows = follows
        view.updateLayout(width: width, frames: frames, turnEnded: view.working && !working)
        view.working = working
        view.reportPosition = { nearBottom in
            if atBottom != nearBottom { atBottom = nearBottom }
        }
        view.reportGutter = { width in
            if gutter != width { gutter = width }
        }
        if view.onSettled != nil && view.settleTask == nil { view.schedule() }
        if view.request != jumpRequest {
            view.request = jumpRequest
            view.requestJump()
        }
    }

    final class Probe: NSView {
        fileprivate var follows = true
        fileprivate var working = false
        fileprivate var folding: FoldingHold?
        fileprivate var request: Int?
        fileprivate var reportPosition: ((Bool) -> Void)?
        fileprivate var reportGutter: ((CGFloat) -> Void)?
        private weak var scroll: NSScrollView?
        private var styleObservation: NSKeyValueObservation?
        fileprivate var onSettled: (() -> Void)?
        fileprivate var settleTask: Task<Void, Never>?
        private var pinned = true
        private var explicitJump = false
        private var scheduled = false
        private var liveScrolling = false
        private var layoutWidth: CGFloat?
        private var frames: [TranscriptReadingID: CGRect] = [:]
        private var reading: TranscriptReadingPosition?
        private var restoring = false
        /// The blocks the reader last saw placed, and the viewport they saw them in.
        private var onScreen: (frames: [TranscriptReadingID: CGRect], viewport: CGRect)?
        /// Set while a new layout's frames wait for SwiftUI to place it. Scrolling until then is the layout's.
        private var placing = false
        /// Where the rows SwiftUI last laid out end. Kept while it lays out none, which it does past their real end.
        private var laidOutEnd: CGFloat?
        override var isFlipped: Bool { true }

        fileprivate func updateLayout(width: CGFloat, frames: [TranscriptReadingID: CGRect], turnEnded: Bool) {
            let before = self.frames
            if let previous = layoutWidth, abs(previous - width) > 0.5 {
                restoring = !pinned && reading != nil
            }
            layoutWidth = width
            self.frames = frames
            if let end = frames.values.lazy.map(\.maxY).max() { laidOutEnd = end }
            // The finished turn's tools and progress notes fold above its reply. Hold the text the reader
            // had in view, measured in the layout before the fold, and do it before this layout is drawn.
            // A reflow instead waits for layout to settle, since its text keeps rewrapping until then.
            if turnEnded, !pinned, !liveScrolling, let scroll {
                let clip = scroll.contentView
                reading = TranscriptReadingPosition(frames: before, viewport: convert(clip.bounds, from: clip))
                restoring = reading != nil
                restore(in: scroll)
            } else if frames != before, !restoring {
                // SwiftUI places this layout, and may scroll for it, before AppKit lays out this view.
                placing = true
                needsLayout = true
            }
            if restoring { schedule() }
        }

        override func layout() {
            super.layout()
            guard placing else { return }
            placing = false
            guard following else { holdOnScreen(); return }
            // Following in the same pass draws the new rows already scrolled into view. Scrolling afterwards
            // drew one frame with the end pushed below the viewport, the working label jumping down and back.
            if let scroll, !scrollToEnd(in: scroll, verifying: false) { schedule() }
            capture()
        }

        /// Whether the view keeps the end of the transcript in view, by the reader's choice or a jump they asked for.
        private var following: Bool { explicitJump || (follows && pinned && folding?.active != true) }

        /// Scrolls the block being read back to where the reader last saw it, if a layout moved it.
        ///
        /// Rows above the reader take their measured height only as they scroll into view. SwiftUI scrolls
        /// to make up for some of them but not all, and each one it misses would push the conversation
        /// down or pull it up mid-scroll. This runs once SwiftUI has placed the layout, before it is drawn.
        private func holdOnScreen() {
            guard let scroll else { return }
            let clip = scroll.contentView
            defer { capture() }
            // Following the end, jumping to it, and folds the reader asked for place the view themselves.
            guard !explicitJump, !(follows && pinned), folding?.active != true, let seen = onScreen else { return }
            // A layout can drop the rows the reader saw along with the shift, so hold the nearest one it still places.
            guard let held = TranscriptReadingPosition.nearest(in: seen.frames.filter { frames[$0.key] != nil }, to: seen.viewport),
                  let frame = frames[held.id] else { return }
            let viewport = convert(clip.bounds, from: clip)
            let drift = (frame.minY - viewport.minY) - (held.frame.minY - seen.viewport.minY)
            guard abs(drift) > 0.5 else { return }
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? drift : -drift
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func capture() {
            guard let clip = scroll?.contentView else { onScreen = nil; return }
            onScreen = (frames, convert(clip.bounds, from: clip))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.observe() }
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            DispatchQueue.main.async { [weak self] in self?.observe() }
        }

        private func observe() {
            let enclosing = enclosingScrollView
            guard scroll !== enclosing else { return }
            let center = NotificationCenter.default
            center.removeObserver(self)
            scroll = enclosing
            guard let scroll, let document = scroll.documentView else { return }
            scroll.contentView.postsBoundsChangedNotifications = true
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(documentChanged), name: NSView.frameDidChangeNotification, object: document)
            center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(beginScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(userScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(endScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            // The style follows the system's scroll bar setting, which can change while the app runs.
            styleObservation = scroll.observe(\.scrollerStyle, options: [.initial]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateGutter() }
            }
            schedule()
        }

        private func updateGutter() {
            guard let scroll else { return }
            let legacy = scroll.scrollerStyle == .legacy && scroll.hasVerticalScroller
            let width = legacy ? NSScroller.scrollerWidth(for: scroll.verticalScroller?.controlSize ?? .regular,
                                                          scrollerStyle: .legacy) : 0
            // SwiftUI sets the style while it updates the scroll view, when its state must not change.
            DispatchQueue.main.async { [weak self] in self?.reportGutter?(width) }
        }

        fileprivate func requestJump() {
            pinned = true
            explicitJump = true
            restoring = false
            reading = nil
            schedule()
        }

        @objc private func documentChanged() { schedule() }

        @objc private func viewportChanged() {
            // The reader scrolled, or the view was scrolled for them: what they see now is what to hold.
            if !placing { capture() }
            let event = NSApp.currentEvent
            let navigationKey = event?.type == .keyDown && [115, 116, 119, 121, 125, 126].contains(event?.keyCode)
            // A drag on the split divider also sends bounds changes while text
            // reflows. Only a drag on this scroll view's scrollbar is navigation.
            let scroller = scroll?.verticalScroller
            let draggingScroller = event?.type == .leftMouseDragged && scroller?.window === event?.window &&
                scroller.map { $0.bounds.contains($0.convert(event?.locationInWindow ?? .zero, from: nil)) } == true
            let text = scroll?.window?.firstResponder as? DocumentTextView
            let selecting = text?.trackingSelection == true && text?.enclosingScrollView === scroll
            if liveScrolling || draggingScroller || navigationKey || selecting {
                userScrolled()
                // End and Page Down jump past rows SwiftUI has yet to lay out.
                if navigationKey { showRowsAfterLayout() }
            } else { schedule() }
        }

        @objc private func beginScroll() {
            liveScrolling = true
            onSettled?()
        }
        @objc private func endScroll() {
            userScrolled()
            liveScrolling = false
            // Dragging the scroller can skip over rows SwiftUI has yet to lay out.
            showRowsAfterLayout()
        }

        /// Once SwiftUI has laid out where the reader scrolled, backs up if it found no rows there.
        private func showRowsAfterLayout() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll = self.scroll, !self.liveScrolling else { return }
                var moves = 0
                while moves < 8, self.showLaidOutRows(in: scroll) { moves += 1 }
                // The rows SwiftUI now lays out correct its estimate of where the end is.
                if moves > 0 { self.schedule() }
            }
        }
        @objc private func userScrolled() {
            explicitJump = false
            restoring = false
            updatePosition()
            if let clip = scroll?.contentView {
                reading = TranscriptReadingPosition(frames: frames, viewport: convert(clip.bounds, from: clip))
            }
        }

        private func updatePosition() {
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            pinned = gap < 50
            reportPosition?(pinned)
        }

        fileprivate func schedule() {
            guard scroll != nil, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.reconcile() }
        }

        private func reconcile() {
            scheduled = false
            guard let scroll, !liveScrolling else { return }
            // Lazy rows revise the document height several times when opening history.
            // Reveal the indicator once the initial scroll position and knob size settle.
            settleTask?.cancel()
            if onSettled != nil {
                settleTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    self?.onSettled?()
                    self?.settleTask = nil
                }
            } else { settleTask = nil }
            if restoring { restore(in: scroll) }
            // A fold the reader asked for stays under the pointer. Whether the reader is still at the end is
            // decided afterwards, from where the fold left the viewport.
            guard following else { updatePosition(); return }
            explicitJump = false
            scrollToEnd(in: scroll)
        }

        /// Scrolls to the end of the document, checking that SwiftUI lays out rows there.
        ///
        /// Past the rows a lazy stack has laid out, its height is an estimate, so a scroll there is checked
        /// with `showLaidOutRows(in:)`. This all happens before the transcript is drawn.
        /// - Parameter verifying: Whether to scroll past the laid-out rows and lay out what is there, which
        ///   cannot happen during layout. Without it, that scroll is left undone.
        /// - Returns: Whether the end is in view.
        @discardableResult
        private func scrollToEnd(in scroll: NSScrollView, verifying: Bool = true) -> Bool {
            let clip = scroll.contentView
            for _ in 0..<8 {
                if verifying, showLaidOutRows(in: scroll) { continue }
                var target = clip.bounds
                target.origin.y = clip.isFlipped ? clip.documentRect.maxY - target.height : clip.documentRect.minY
                target.origin = clip.constrainBoundsRect(target).origin
                guard abs(target.origin.y - clip.bounds.origin.y) > 0.5 else { return true }
                if let laidOut = frames.values.lazy.map(\.maxY).max(), convert(target, from: clip).minY < laidOut {
                    move(scroll, to: target.origin)
                    return true
                }
                guard verifying else { return false }
                move(scroll, to: target.origin)
                scroll.window?.contentView?.layoutSubtreeIfNeeded()
            }
            return false
        }

        /// Backs up toward the rows SwiftUI last laid out, if the viewport shows none of them.
        ///
        /// Scrolled wholly past a lazy stack's real end, SwiftUI lays out nothing and the transcript stays blank,
        /// as it did when opening a chat whose earlier turn was much taller than the later ones. With the end of
        /// the laid-out rows back in view, SwiftUI lays out the rows after them, which corrects its estimate.
        /// - Returns: Whether it moved.
        private func showLaidOutRows(in scroll: NSScrollView) -> Bool {
            let clip = scroll.contentView
            let viewport = convert(clip.bounds, from: clip)
            guard let laidOutEnd, !frames.values.contains(where: { $0.intersects(viewport) }) else { return false }
            // A viewport up instead, if a new estimate has since moved those rows out of reach.
            let top = laidOutEnd < viewport.minY ? laidOutEnd - viewport.height / 2 : viewport.minY - viewport.height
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

        /// Scrolls the saved reading position back to its place in the viewport, once its block has a frame.
        private func restore(in scroll: NSScrollView) {
            let clip = scroll.contentView
            guard let reading, let delta = reading.delta(frames: frames, viewport: convert(clip.bounds, from: clip)) else { return }
            restoring = false
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? delta : -delta
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
