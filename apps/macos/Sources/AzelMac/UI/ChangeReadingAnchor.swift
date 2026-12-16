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
    let files: [WorkspaceFile]
    let model: ChangeBrowserModel

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.model = model
        // Folds, filters, and layout changes the reader asks for stay where they land.
        view.update(frames, holding: model.folding.active, files: files)
    }

    final class Probe: LazyStackProbe {
        fileprivate weak var model: ChangeBrowserModel?
        /// Diff frames, keyed by path.
        private var frames: [String: CGRect] = [:]
        private var targetTop: CGFloat?
        /// When to give up on a target the document has been too short to reach.
        private var retryUntil: ContinuousClock.Instant?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard newWindow == nil, let clip = enclosingScrollView?.contentView else { return }
            let viewport = convert(clip.bounds, from: clip)
            let top = frames.filter { $0.value.intersects(viewport) }.min { $0.value.minY < $1.value.minY }
            if let top { model?.anchor = top.key }
        }

        func update(_ laidOut: [ChangeRow: CGRect], holding: Bool, files: [WorkspaceFile] = []) {
            record(laidOut.values)
            var next: [String: CGRect] = [:]
            for (row, frame) in laidOut where !row.isHeader { next[row.path] = frame }
            defer { frames = next }
            guard !holding, let scroll = enclosingScrollView else {
                targetTop = nil
                retryUntil = nil
                return
            }
            var viewport = convert(scroll.contentView.bounds, from: scroll.contentView)
            // Several diffs can finish before AppKit places the stack.
            if let targetTop { viewport.origin.y = targetTop } else { retryUntil = nil }
            guard let delta = shift(to: &next, viewport: viewport, files: files), abs(delta) > 0.5 else { return }
            targetTop = viewport.minY + delta
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let top = targetTop else { return }
            targetTop = nil
            let retrying = retryUntil
            retryUntil = nil
            guard let scroll = enclosingScrollView, model?.folding.active != true,
                  retrying.map({ .now < $0 }) ?? true else { return }
            // During the preference update the old document may still
            // clamp a large shift. Wait for placement, then compensate
            // only for the part SwiftUI hasn't already scrolled.
            let clip = scroll.contentView
            let delta = top - convert(clip.bounds, from: clip).minY
            guard abs(delta) > 0.5 else { return }
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? delta : -delta
            let reached = clip.constrainBoundsRect(target).origin
            clip.scroll(to: reached)
            scroll.reflectScrolledClipView(clip)
            // AppKit can also place the stack before SwiftUI grows the
            // document, which stops the scroll at the old end. Finish it
            // when the stack grows, unless that takes longer than a
            // single update would.
            if abs(reached.y - target.origin.y) > 0.5 {
                targetTop = top
                retryUntil = retrying ?? .now + .milliseconds(300)
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if targetTop != nil { needsLayout = true }
        }

        /// How far the next layout moves the diff being read down the list.
        private func shift(to next: inout [String: CGRect], viewport: CGRect, files: [WorkspaceFile]) -> CGFloat? {
            guard let id = anchor(in: frames, viewport: viewport), let old = frames[id] else { return nil }
            if let new = next[id], !next.contains(where: { $0.key != id && $0.value.intersects(new) }) {
                return new.minY - old.minY
            }

            // A lazy stack can drop the current row before reporting the
            // previous file's first size, or return an overlapping old
            // frame. Adjacent diffs are separated by exactly one header.
            let delta: CGFloat
            if let index = files.firstIndex(where: { $0.path == id }), index > 0,
               let previous = next[files[index - 1].path] {
                delta = previous.maxY + ChangeFileHeader.height - old.minY
            } else {
                // Through folded sections, follow the nearest shared row
                // above. A header-only update gives no evidence of a move.
                let above = frames.filter { $0.value.maxY <= old.minY && next[$0.key] != nil }
                    .max { $0.value.maxY < $1.value.maxY }
                delta = above.flatMap { key, rect in next[key].map { $0.maxY - rect.maxY } } ?? 0
            }
            // The stack can omit this file for several measurements while
            // the diff above grows. Carry its position through the gap,
            // or a second adjustment would hold the loading file instead.
            let expected = old.offsetBy(dx: 0, dy: delta)
            if !next.contains(where: { $0.key != id && $0.value.intersects(expected) }) {
                next[id] = expected
            }
            return delta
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
    }
}
