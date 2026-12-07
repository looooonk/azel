import AppKit
import SwiftUI

/// Lets transcript rows tell the scroll position that the reader is folding one of them open or closed.
@MainActor final class TranscriptFolding {
    fileprivate weak var probe: TranscriptScrollPosition.Probe?

    /// Call before animating a fold the reader asked for, so the row keeps its place under the pointer
    /// instead of following the end of the conversation.
    func hold() { probe?.holdForFold() }
}

private enum TranscriptFoldingKey: EnvironmentKey {
    static let defaultValue: TranscriptFolding? = nil
}

extension EnvironmentValues {
    var transcriptFolding: TranscriptFolding? {
        get { self[TranscriptFoldingKey.self] }
        set { self[TranscriptFoldingKey.self] = newValue }
    }
}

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
    let folding: TranscriptFolding
    let width: CGFloat
    let frames: [TranscriptReadingID: CGRect]

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        folding.probe = view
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
        /// Until when a fold the reader asked for keeps the end of the conversation from being followed.
        private var foldHold: ContinuousClock.Instant?
        override var isFlipped: Bool { true }

        fileprivate func updateLayout(width: CGFloat, frames: [TranscriptReadingID: CGRect], turnEnded: Bool) {
            let before = self.frames
            if let previous = layoutWidth, abs(previous - width) > 0.5 {
                restoring = !pinned && reading != nil
            }
            layoutWidth = width
            self.frames = frames
            // The finished turn's tools and progress notes fold above its reply. Hold the text the reader
            // had in view, measured in the layout before the fold, and do it before this layout is drawn.
            // A reflow instead waits for layout to settle, since its text keeps rewrapping until then.
            if turnEnded, !pinned, !liveScrolling, let scroll {
                let clip = scroll.contentView
                reading = TranscriptReadingPosition(frames: before, viewport: convert(clip.bounds, from: clip))
                restoring = reading != nil
                restore(in: scroll)
            }
            if restoring { schedule() }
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

        fileprivate func holdForFold() {
            // Outlasts the fold's animation. Whether the reader is still at the end is decided afterwards
            // from where the fold left the viewport.
            foldHold = .now + .milliseconds(300)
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
            } else { schedule() }
        }

        @objc private func beginScroll() {
            liveScrolling = true
            onSettled?()
        }
        @objc private func endScroll() {
            userScrolled()
            liveScrolling = false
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
            let folding = foldHold.map { ContinuousClock.now < $0 } ?? false
            guard explicitJump || (follows && pinned && !folding) else { updatePosition(); return }
            explicitJump = false
            let clip = scroll.contentView
            var target = clip.bounds
            target.origin.y = clip.isFlipped ? clip.documentRect.maxY - target.height : clip.documentRect.minY
            let origin = clip.constrainBoundsRect(target).origin
            if abs(origin.y - clip.bounds.origin.y) > 0.5 {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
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
