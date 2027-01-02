import AppKit
import SwiftUI

/// Whether the transcript's viewport is at its end, and the way back to it.
///
/// Only the views that show it read it, so the reader scrolling away from the end, or back, updates neither the
/// transcript nor the geometry around it. Updating them took tens of milliseconds in a long chat, on the first
/// frame of every scroll up from the end.
@MainActor @Observable final class TranscriptEnd {
    /// Whether the viewport shows the end of the transcript, or is following it there.
    fileprivate(set) var atBottom = true
    /// Scrolls the viewport to the end and follows it.
    @ObservationIgnored fileprivate var scrollToEnd: (() -> Void)?

    /// Brings the end of the transcript into view, and keeps it there as rows arrive.
    func jump() {
        reported = true
        if !atBottom { atBottom = true }
        scrollToEnd?()
    }

    /// Records whether the viewport is at the end, once the scroll that moved it has been handled.
    ///
    /// Changed during a scroll, it made SwiftUI update the whole transcript at once, and then again for the frame.
    fileprivate func report(atBottom: Bool) {
        reported = atBottom
        guard !reporting, self.atBottom != atBottom else { return }
        reporting = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            reporting = false
            if self.atBottom != reported { self.atBottom = reported }
        }
    }
    /// The position last reported, which a report on its way applies.
    @ObservationIgnored private var reported = true
    @ObservationIgnored private var reporting = false
}

/// Keep the visible end aligned with the native document as rows and streamed text acquire their final height.
struct TranscriptScrollPosition: NSViewRepresentable {
    @Binding var indicatorReady: Bool
    /// The width the native vertical scroller takes from the document when it shows.
    @Binding var gutter: CGFloat
    let loading: Bool
    let end: TranscriptEnd
    let follows: Bool
    /// Whether a turn is running. When it finishes, its work folds away above the reply.
    let working: Bool
    let folding: FoldingHold
    let turnWindow: TranscriptWindow
    let width: CGFloat
    let frames: TranscriptFrames

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        // A transcript opens at its end.
        probe.requestJump()
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.folding = folding
        view.turnWindow = turnWindow
        view.onSettled = indicatorReady || loading ? nil : { indicatorReady = true }
        if loading { view.settleTask?.cancel(); view.settleTask = nil }
        view.follows = follows
        view.updateLayout(width: width, frames: frames, turnEnded: view.working && !working)
        view.working = working
        view.reportPosition = { [end] nearBottom in end.report(atBottom: nearBottom) }
        end.scrollToEnd = { [weak view] in view?.requestJump() }
        view.reportGutter = { width in
            if gutter != width { gutter = width }
        }
        if view.onSettled != nil && view.settleTask == nil { view.schedule() }
    }

    final class Probe: NSView {
        fileprivate var follows = true
        fileprivate var working = false
        fileprivate var folding: FoldingHold? {
            didSet {
                guard oldValue !== folding else { return }
                folding?.onHold = { [weak self] in self?.beginFold() }
            }
        }
        private var foldOrigin: CGFloat?
        private var reconciledFold: ContinuousClock.Instant?
        fileprivate(set) var turnWindow: TranscriptWindow?
        fileprivate var reportPosition: ((Bool) -> Void)?
        fileprivate var reportGutter: ((CGFloat) -> Void)?
        private weak var scroll: NSScrollView?
        private var styleObservation: NSKeyValueObservation?
        fileprivate var onSettled: (() -> Void)?
        fileprivate var settleTask: Task<Void, Never>?
        private var pinned = true
        /// How far the end of the transcript was below the viewport after its last change.
        private var lastGap: CGFloat?
        private var explicitJump = false
        private var scheduled = false
        private var choosingTurns = false
        private var liveScrolling = false
        private var lastViewportY: CGFloat?
        private var layoutWidth: CGFloat?
        private var frames = TranscriptFrames()
        // Many wheel events share one layout. Reuse its slot IDs instead of
        // hashing every turn and looking up its visibility on each event.
        private var slots: [(key: TranscriptReadingID, frame: CGRect)] = []
        private var placed: Set<String> = []
        private var newest: String?
        private var reading: TranscriptReadingPosition?
        private var restoring = false
        /// The blocks the reader last saw placed, and the viewport they saw them in.
        private var onScreen: (frames: TranscriptFrames, viewport: CGRect, document: CGRect)?
        /// Set while a new layout's measurements wait for SwiftUI to place them.
        private var placing = false
        private let rows = LazyStackRecovery()
        override var isFlipped: Bool { true }

        func updateLayout(width: CGFloat, frames: TranscriptFrames, turnEnded: Bool) {
            let before = self.frames
            if let previous = layoutWidth, abs(previous - width) > 0.5 {
                restoring = !pinned && reading != nil
            }
            layoutWidth = width
            let changed = frames != before
            if changed {
                self.frames = frames
                rows.record(Array(frames.rows.values) + frames.spaces.values.map(\.frame))
                recordSlots()
            }
            // The finished turn's tools and progress notes fold above its reply. Hold the text the reader
            // had in view, measured in the layout before the fold, and do it before this layout is drawn.
            // A reflow instead waits for layout to settle, since its text keeps rewrapping until then.
            if turnEnded, !pinned, !liveScrolling, let scroll {
                let clip = scroll.contentView
                reading = TranscriptReadingPosition(frames: before, viewport: convert(clip.bounds, from: clip))
                restoring = reading != nil
                restore(in: scroll)
            } else if changed, !restoring {
                // SwiftUI places this layout, and may scroll for it, before AppKit lays out this view.
                placing = true
                needsLayout = true
            }
            if restoring { schedule() }
            scheduleTurns()
        }

        override func layout() {
            super.layout()
            guard placing else { return }
            placing = false
            guard following else { holdOnScreen(); return }
            // Following in the same pass draws the new rows already scrolled into view. Scrolling afterwards
            // drew one frame with the end pushed below the viewport, the working label jumping down and back.
            // On a session switch the observer attaches on the next main
            // queue turn. The scroll view already exists during layout.
            if let scroll = scroll ?? enclosingScrollView,
               !rows.scrollToEnd(from: self, in: scroll, verifying: false) {
                schedule()
            }
            capture()
        }

        // A busy main queue can outlast the animation. The first viewport
        // pass after a disclosure must still use the reader's new position.
        private var holdingFold: Bool {
            guard let folding else { return false }
            return folding.active || folding.until != reconciledFold
        }

        private func beginFold() {
            explicitJump = false
            restoring = false
            foldOrigin = scroll?.contentView.bounds.minY
        }

        /// A legacy scroller appearing mid-disclosure can make SwiftUI
        /// realign the bottom even though the transcript stopped following.
        /// Keep the clicked header in place until the user scrolls.
        private func preserveFoldOrigin(in scroll: NSScrollView) {
            guard let foldOrigin, holdingFold, !liveScrolling else { return }
            let clip = scroll.contentView
            var target = clip.bounds
            target.origin.y = foldOrigin
            let origin = clip.constrainBoundsRect(target).origin
            guard abs(origin.y - clip.bounds.minY) > 0.5 else { return }
            clip.scroll(to: origin)
            scroll.reflectScrolledClipView(clip)
        }

        /// Whether the view keeps the end of the transcript in view, by the reader's choice or a jump they asked for.
        private var following: Bool { explicitJump || (follows && pinned && !holdingFold) }

        /// Scrolls the block being read back to where the reader last saw it, if a layout moved it.
        ///
        /// A row above the reader can change height after it is placed, as its images and text finish laying
        /// out. SwiftUI scrolls to make up for some of that but not all, and what it misses would push the
        /// conversation down or pull it up mid-scroll. This runs once SwiftUI has placed the layout, before it is drawn.
        private func holdOnScreen() {
            guard let scroll else { return }
            let clip = scroll.contentView
            defer { capture() }
            if holdingFold { preserveFoldOrigin(in: scroll); return }
            // Following the end, jumping to it, and folds the reader asked for place the view themselves.
            guard !explicitJump, !(follows && pinned), let seen = onScreen else { return }
            // A layout can drop the rows the reader saw along with the shift, so hold the nearest one it still places.
            guard let held = TranscriptReadingPosition.nearest(in: seen.frames.around(seen.viewport), to: seen.viewport,
                                                                including: { id, _ in frames[id] != nil }),
                  let frame = frames[held.id] else { return }
            let viewport = convert(clip.bounds, from: clip)
            let drift = (frame.minY - viewport.minY) - (held.frame.minY - seen.viewport.minY)
            guard abs(drift) > 0.5 else { return }
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? drift : -drift
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func recordSlots() {
            slots.removeAll(keepingCapacity: true)
            placed = []
            placed.reserveCapacity(frames.rows.count)
            var top = -CGFloat.infinity
            newest = nil
            for (id, frame) in frames.rows where id.isSlot {
                slots.append((id, frame))
                placed.insert(id.message)
                // Ignore runs nested inside a turn when finding the last turn.
                if id == .slot(id.message), frame.minY > top {
                    newest = id.message
                    top = frame.minY
                }
            }
            for (id, space) in frames.spaces {
                if id.segment != 0 {
                    // Markdown runs use placement to distinguish a fresh
                    // document from groups the reader has scrolled past.
                    placed.formUnion(space.spacer.slots.lazy.map(\.id))
                } else if space.frame.minY > top {
                    newest = space.spacer.slots.last?.id
                    top = space.frame.minY
                }
            }
        }

        /// Chooses the turns to lay out once the current update is done, since the choice updates the view.
        private func scheduleTurns() {
            guard turnWindow != nil, !choosingTurns else { return }
            choosingTurns = true
            DispatchQueue.main.async { [weak self] in self?.chooseTurns() }
        }

        /// Keep a full viewport ready at rest, for page jumps and for fast
        /// motion. During a steady scroll, half a viewport on either side
        /// avoids laying out distant text on every frame. Allow at least
        /// four more steps at the current pace, up to the full buffer.
        private func reach(around viewport: CGRect) -> CGFloat {
            let full = TranscriptWindow.reach(viewport.height)
            defer { lastViewportY = viewport.minY }
            guard liveScrolling, !following, let lastViewportY else { return full }
            let distance = abs(viewport.minY - lastViewportY)
            return min(full, max(full / 2, 4 * distance))
        }

        private struct ReusableRows {
            var arrivals = 0
            var spares: [(id: String, distance: CGFloat)] = []

            /// Make the most distant rows available for arrivals of the same kind.
            func retainExtras(in near: inout Set<String>) {
                for spare in spares.sorted(by: { $0.distance > $1.distance }).dropFirst(arrivals) {
                    near.insert(spare.id)
                }
            }
        }

        /// Keep existing rows longer to absorb reversals or until a new
        /// turn can reuse a distant row.
        private func chooseTurns() {
            choosingTurns = false
            guard let turnWindow, let clip = scroll?.contentView else { return }
            var viewport = convert(clip.bounds, from: clip)
            // A view that follows the end shows it next, if it does not already.
            if following { viewport.origin.y = max(0, bounds.maxY - viewport.height) }
            let reach = reach(around: viewport)
            func within(_ distance: CGFloat, _ frame: CGRect) -> Bool {
                frame.maxY >= viewport.minY - distance && frame.minY <= viewport.maxY + distance
            }
            var near = Set<String>()
            var turns = ReusableRows()
            var groups = ReusableRows()
            for (key, frame) in slots where within(3 * reach, frame) {
                let id = key.message
                if within(reach, frame) {
                    near.insert(id)
                    if key.segment == 0 && !turnWindow.isLaidOut(id) { turns.arrivals += 1 }
                } else if turnWindow.isLaidOut(id) {
                    // Keep at least a quarter of the buffer extra for reversals.
                    if within(1.25 * reach, frame) {
                        near.insert(id)
                    } else if key.isMarkdownRows {
                        groups.spares.append((id, abs(viewport.midY - frame.midY)))
                    } else if key.segment == 0 && turnWindow.sections.canReuse(id) {
                        turns.spares.append((id, abs(viewport.midY - frame.midY)))
                    } else {
                        near.insert(id)
                    }
                }
            }
            for (id, space) in frames.spaces where within(reach, space.frame) {
                let range = (viewport.minY - reach)...(viewport.maxY + reach)
                for slot in space.overlapping(range) {
                    near.insert(slot.id)
                    if id.segment == 0 { turns.arrivals += 1 }
                    if id.isMarkdownRows { groups.arrivals += 1 }
                }
            }
            turns.retainExtras(in: &near)
            groups.retainExtras(in: &near)
            var bookmark: TranscriptStack.Bookmark?
            if liveScrolling, !following,
               let first = frames.spaces.lazy.filter({ $0.key.segment == 0 }).map({ $0.value.frame.minY }).min(),
               let visible = slots.lazy.filter({ $0.key.segment == 0 && $0.frame.intersects(viewport) && near.contains($0.key.message) })
                   .min(by: { $0.frame.minY < $1.frame.minY }),
               first < visible.frame.minY {
                bookmark = .init(id: visible.key.message, offset: visible.frame.minY - first)
            }
            turnWindow.move(near: near, newest: newest, placed: placed, bookmark: bookmark)
        }

        private func capture() {
            guard let clip = scroll?.contentView else { onScreen = nil; return }
            onScreen = (frames, convert(clip.bounds, from: clip), clip.documentRect)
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
            scroll.contentView.postsFrameChangedNotifications = true
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(documentChanged), name: NSView.frameDidChangeNotification, object: document)
            center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            // Resizing the clip view changes its bounds without a bounds notification.
            center.addObserver(self, selector: #selector(viewportResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(beginScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(userScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
            center.addObserver(self, selector: #selector(endScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            // The style follows the system's scroll bar setting, which can change while the app runs.
            styleObservation = scroll.observe(\.scrollerStyle, options: [.initial]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateGutter() }
            }
            schedule()
            scheduleTurns()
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
            foldOrigin = nil
            pinned = true
            explicitJump = true
            restoring = false
            reading = nil
            scheduleTurns()
            schedule()
        }

        @objc private func documentChanged() {
            // A horizontal scroller under a wide equation can grow the document
            // after layout() followed the last row. Keep it visible in this frame.
            if !placing, following, !liveScrolling, let scroll {
                rows.scrollToEnd(from: self, in: scroll, verifying: false)
            }
            schedule()
        }

        /// Keeps the end in view as the viewport changes size, as it does from below when the composer grows.
        /// Following in the same pass keeps the last line from hiding behind the composer for a frame.
        @objc private func viewportResized() {
            scheduleTurns()
            guard following, !liveScrolling, let scroll else { return }
            rows.scrollToEnd(from: self, in: scroll, verifying: false)
            schedule()
        }

        @objc private func viewportChanged() {
            // The reader scrolled, or the view was scrolled for them: what they see now is what to hold.
            if !placing {
                capture()
            } else if liveScrolling, let clip = scroll?.contentView, onScreen?.document == clip.documentRect {
                // Input can arrive after measurement, while the old rows are
                // still on screen. Keep their frames but follow the reader.
                // Once the document resizes, SwiftUI may scroll to compensate.
                onScreen?.viewport = convert(clip.bounds, from: clip)
            }
            scheduleTurns()
            let event = NSApp.currentEvent
            let navigationKey = event?.type == .keyDown && [115, 116, 119, 121, 125, 126].contains(event?.keyCode)
            // A drag on the split divider also sends bounds changes while text
            // reflows. Only a drag on this scroll view's scrollbar is navigation.
            let scroller = scroll?.verticalScroller
            let draggingScroller = event?.type == .leftMouseDragged && scroller?.window === event?.window &&
                scroller.map { $0.bounds.contains($0.convert(event?.locationInWindow ?? .zero, from: nil)) } == true
            let text = scroll?.window?.firstResponder as? DocumentTextView
            // A table's horizontal scroll view sits between its selectable
            // text and the transcript that auto-scrolls during a drag.
            let selecting = if let text, let scroll { text.trackingSelection && text.isDescendant(of: scroll) } else { false }
            // A mouse wheel scrolls without live scroll notifications.
            let wheel = event?.type == .scrollWheel && event?.window === scroll?.window
            if liveScrolling || draggingScroller || navigationKey || selecting || wheel {
                userScrolled()
                // End and Page Down jump past rows SwiftUI has yet to lay out.
                if navigationKey { showRowsAfterLayout() }
            } else {
                lastGap = gap
                schedule()
            }
        }

        @objc private func beginScroll() {
            liveScrolling = true
            onSettled?()
        }
        @objc private func endScroll() {
            userScrolled()
            // SwiftUI may still be placing rows from the previous jump.
            // A pending layout must hold the reader's latest destination.
            capture()
            scheduleTurns()
            liveScrolling = false
            // Dragging the scroller can skip over rows SwiftUI has yet to lay out.
            showRowsAfterLayout()
        }

        /// Once SwiftUI has laid out where the reader scrolled, backs up if it found no rows there.
        private func showRowsAfterLayout() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll = self.scroll, !self.liveScrolling else { return }
                // The rows SwiftUI now lays out correct its estimate of where the end is.
                if self.rows.reveal(from: self, in: scroll) { self.schedule() }
            }
        }
        @objc private func userScrolled() {
            foldOrigin = nil
            explicitJump = false
            restoring = false
            updatePosition(scrolledByReader: true)
            if let clip = scroll?.contentView {
                reading = TranscriptReadingPosition(frames: frames, viewport: convert(clip.bounds, from: clip))
            }
        }

        /// How far the end of the transcript is below the viewport.
        private var gap: CGFloat? {
            guard let scroll, let document = scroll.documentView else { return nil }
            let visible = scroll.documentVisibleRect
            return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
        }

        /// Decides whether the view follows the end: near it once the end comes closer, and no longer once
        /// the reader scrolls away from it.
        ///
        /// A reader scrolling up from the end a little at a time, as a mouse wheel does, stayed within reach of
        /// the end and was pulled back to it.
        private func updatePosition(scrolledByReader: Bool = false) {
            guard let gap else { return }
            let previous = lastGap
            lastGap = gap
            if previous.map({ gap < $0 - 0.5 }) ?? true {
                pinned = gap < 50
            } else if scrolledByReader, let previous, gap > previous + 0.5 {
                pinned = gap < 1
            } else {
                pinned = pinned && gap < 50
            }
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
            defer { reconciledFold = folding?.until }
            // The document height changes as opening history lays out and its images load.
            // Reveal the indicator once the initial scroll position and knob size settle.
            settleTask?.cancel()
            if onSettled != nil {
                settleTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    self?.onSettled?()
                    self?.settleTask = nil
                }
            } else { settleTask = nil }
            if holdingFold, foldOrigin != nil {
                preserveFoldOrigin(in: scroll)
                lastGap = gap
                pinned = (lastGap ?? 0) < 1
                reportPosition?(pinned)
                return
            }
            if restoring { restore(in: scroll) }
            // A fold the reader asked for stays under the pointer. Whether the reader is still at the end is
            // decided afterwards, from where the fold left the viewport.
            guard following else { updatePosition(); return }
            explicitJump = false
            rows.scrollToEnd(from: self, in: scroll)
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

/// File previews and the agent inspector share the transcript's reading anchors and row measurement,
/// but open at the top and never follow newly appended content.
struct TopReadingPosition: NSViewRepresentable {
    let window: TranscriptWindow
    let width: CGFloat
    let frames: TranscriptFrames

    func makeNSView(context: Context) -> TranscriptScrollPosition.Probe {
        TranscriptScrollPosition.Probe()
    }

    func updateNSView(_ view: TranscriptScrollPosition.Probe, context: Context) {
        view.turnWindow = window
        view.follows = false
        view.updateLayout(width: width, frames: frames, turnEnded: false)
    }
}
