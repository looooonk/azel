import AppKit
import SwiftUI

/// A file's header or diff in the Changes list.
struct ChangeRow: Hashable {
    let path: String
    let isHeader: Bool
}

/// Bounds of each file's header and diff in the Changes list.
struct ChangeRowAnchors: PreferenceKey {
    static let defaultValue: [ChangeRow: Anchor<CGRect>] = [:]
    static func reduce(value: inout [ChangeRow: Anchor<CGRect>], nextValue: () -> [ChangeRow: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, next in next }
    }
}

/// Keeps the diff being read in place while diffs above it load or change, and remembers the file at
/// the top when the list goes away.
///
/// Lazily loaded diffs start as short skeletons. Scrolling up reveals them above the reader, and
/// without this each one that loads pushes everything below it down by most of a file.
struct ChangeReadingAnchor: NSViewRepresentable {
    /// Header and diff frames in the list's coordinate space, which is the scroll view's document.
    let frames: [ChangeRow: CGRect]
    let model: ChangeBrowserModel

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.model = model
        // Folds, filters, and layout changes the reader asks for stay where they land.
        view.update(frames, holding: model.folding.active)
    }

    final class Probe: NSView {
        fileprivate weak var model: ChangeBrowserModel?
        /// Diff frames, keyed by path.
        private var frames: [String: CGRect] = [:]
        private let rows = LazyStackRecovery()
        private weak var scroll: NSScrollView?
        private var liveScrolling = false
        private var revealScheduled = false
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.observe() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard newWindow == nil, let clip = enclosingScrollView?.contentView else { return }
            let viewport = convert(clip.bounds, from: clip)
            let top = frames.filter { $0.value.intersects(viewport) }.min { $0.value.minY < $1.value.minY }
            if let top { model?.anchor = top.key }
        }

        fileprivate func update(_ laidOut: [ChangeRow: CGRect], holding: Bool) {
            rows.record(laidOut.values)
            var next: [String: CGRect] = [:]
            for (row, frame) in laidOut where !row.isHeader { next[row.path] = frame }
            defer { frames = next }
            guard !holding, let scroll = enclosingScrollView else { return }
            let clip = scroll.contentView
            guard let delta = shift(to: next, viewport: convert(clip.bounds, from: clip)), abs(delta) > 0.5 else { return }
            // Runs before this layout is drawn, so the reader never sees the diff move and return.
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? delta : -delta
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
        }

        /// How far the next layout moves the diff being read down the list.
        private func shift(to next: [String: CGRect], viewport: CGRect) -> CGFloat? {
            guard let id = anchor(in: frames, viewport: viewport), let old = frames[id] else { return nil }
            if let new = next[id] { return new.minY - old.minY }
            // A diff pushed out of view is no longer laid out. It moved with the end of the nearest diff above.
            let above = frames.filter { $0.value.maxY <= old.minY && next[$0.key] != nil }.max { $0.value.maxY < $1.value.maxY }
            return above.flatMap { key, rect in next[key].map { $0.maxY - rect.maxY } }
        }

        /// The diff at the middle of the viewport, which the reader is most likely reading. At the start of
        /// the list there is none, so each diff opens below the one above it.
        private func anchor(in frames: [String: CGRect], viewport: CGRect) -> String? {
            guard viewport.minY > bounds.minY + 0.5 else { return nil }
            let center = viewport.midY
            func distance(_ rect: CGRect) -> CGFloat { max(rect.minY - center, center - rect.maxY, 0) }
            return frames.filter { $0.value.height > 0 && $0.value.intersects(viewport) }
                .min { distance($0.value) < distance($1.value) }?.key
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
            // Dragging the scroller, End, and Page Down can all land past the rows SwiftUI has yet to lay out.
            // A drag is checked once the reader lets go, so the list never moves under the pointer.
            if !liveScrolling { revealRows() }
        }
        @objc private func beginScroll() { liveScrolling = true }
        @objc private func endScroll() {
            liveScrolling = false
            revealRows()
        }

        /// Once SwiftUI has laid out where the list scrolled, backs up if it found no rows there.
        private func revealRows() {
            guard !revealScheduled else { return }
            revealScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                revealScheduled = false
                guard !liveScrolling, let scroll else { return }
                rows.reveal(from: self, in: scroll)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
