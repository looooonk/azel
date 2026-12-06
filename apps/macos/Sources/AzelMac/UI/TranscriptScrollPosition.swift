import AppKit
import SwiftUI

/// Keep the visible end aligned with the native document as lazy rows and streamed text acquire their final height.
struct TranscriptScrollPosition: NSViewRepresentable {
    @Binding var atBottom: Bool
    let follows: Bool
    let jumpRequest: Int

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.follows = follows
        view.reportPosition = { nearBottom in
            if atBottom != nearBottom { atBottom = nearBottom }
        }
        if view.request != jumpRequest {
            view.request = jumpRequest
            view.requestJump()
        }
    }

    final class Probe: NSView {
        fileprivate var follows = true
        fileprivate var request: Int?
        fileprivate var reportPosition: ((Bool) -> Void)?
        private weak var scroll: NSScrollView?
        private var pinned = true
        private var explicitJump = false
        private var scheduled = false
        private var liveScrolling = false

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
            schedule()
        }

        fileprivate func requestJump() {
            pinned = true
            explicitJump = true
            schedule()
        }

        @objc private func documentChanged() { schedule() }

        @objc private func viewportChanged() {
            let event = NSApp.currentEvent
            let navigationKey = event?.type == .keyDown && [115, 116, 119, 121, 125, 126].contains(event?.keyCode)
            if liveScrolling || event?.type == .leftMouseDragged || navigationKey {
                userScrolled()
            } else { schedule() }
        }

        @objc private func beginScroll() { liveScrolling = true }
        @objc private func endScroll() {
            userScrolled()
            liveScrolling = false
        }
        @objc private func userScrolled() {
            explicitJump = false
            updatePosition()
        }

        private func updatePosition() {
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let gap = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            pinned = gap < 50
            reportPosition?(pinned)
        }

        private func schedule() {
            guard scroll != nil, !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.reconcile() }
        }

        private func reconcile() {
            scheduled = false
            guard let scroll, !liveScrolling else { return }
            guard explicitJump || (follows && pinned) else { updatePosition(); return }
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

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
