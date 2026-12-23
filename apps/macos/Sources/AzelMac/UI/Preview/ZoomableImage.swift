import AppKit
import SwiftUI

/// The zoom of the image on screen, shared by its scroll view's gestures and the controls beside it.
@MainActor @Observable
final class ImageZoom {
    static let range: ClosedRange<CGFloat> = 0.25...8

    /// The magnification, where 1 is the size that fits the window.
    private(set) var scale: CGFloat = 1
    @ObservationIgnored fileprivate weak var scroll: ZoomableImage.Scroll?

    /// Zooms in or out by one step of the buttons, keeping the middle of the view in place.
    func step(_ direction: Int) {
        // At the 200% boundary the next step up is 300%, the next down 175%.
        let largeStep = direction > 0 ? scale >= 2 : scale > 2
        set(scale + (largeStep ? 1 : 0.25) * CGFloat(direction))
    }

    /// Sets the zoom, within `range`.
    /// - Parameters:
    ///   - target: The new magnification.
    ///   - anchor: The point in the scroll view that stays in place, or nil for its middle.
    func set(_ target: CGFloat, around anchor: CGPoint? = nil) {
        scale = min(Self.range.upperBound, max(Self.range.lowerBound, target))
        scroll?.magnify(to: scale, around: anchor)
    }

    /// Whether `point`, from the top left of the view, is on the image.
    func covers(_ point: CGPoint) -> Bool { scroll?.imageFrame.contains(point) ?? true }
}

/// An image in a native scroll view. Two-finger scrolling and dragging move it. Pinching, a mouse wheel, or
/// scrolling with ⌘, ⌥ or ⌃ held zooms around the pointer.
struct ZoomableImage: NSViewRepresentable {
    let bitmap: CGImage
    /// The size at a zoom of 1.
    let size: CGSize
    let zoom: ImageZoom
    /// Called for a click beside the image.
    let onClickOutside: () -> Void

    func makeNSView(context: Context) -> Scroll {
        let scroll = Scroll()
        scroll.zoom = zoom
        zoom.scroll = scroll
        return scroll
    }

    func updateNSView(_ scroll: Scroll, context: Context) {
        scroll.onClickOutside = onClickOutside
        scroll.picture.bitmap = bitmap
        if scroll.picture.frame.size != size { scroll.resize(to: size, scale: zoom.scale) }
    }

    final class Picture: NSView {
        var bitmap: CGImage? { didSet { if bitmap !== oldValue { needsDisplay = true } } }
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var wantsUpdateLayer: Bool { true }
        // The layer scales the bitmap, so zooming never waits for a redraw.
        override func updateLayer() {
            layer?.contentsGravity = .resize
            layer?.contents = bitmap
        }
    }

    /// Keeps an image smaller than the view in its middle.
    private final class CenteredClip: NSClipView {
        // The rest of the window also responds to the click that brings it forward.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var bounds = super.constrainBoundsRect(proposed)
            guard let image = documentView?.frame else { return bounds }
            if bounds.width >= image.width { bounds.origin.x = image.midX - bounds.width / 2 }
            if bounds.height >= image.height { bounds.origin.y = image.midY - bounds.height / 2 }
            return bounds
        }
    }

    final class Scroll: NSScrollView {
        fileprivate let picture = Picture()
        fileprivate weak var zoom: ImageZoom?
        fileprivate var onClickOutside: () -> Void = {}
        /// Where the pointer was pressed and last seen, and whether it has moved far enough to drag the image.
        private var press: (start: CGPoint, last: CGPoint, drags: Bool)?

        init() {
            super.init(frame: .zero)
            let clip = CenteredClip()
            clip.drawsBackground = false
            contentView = clip
            documentView = picture
            drawsBackground = false
            automaticallyAdjustsContentInsets = false
            allowsMagnification = true
            minMagnification = ImageZoom.range.lowerBound
            maxMagnification = ImageZoom.range.upperBound
            horizontalScrollElasticity = .none
            verticalScrollElasticity = .none
            picture.setAccessibilityElement(true)
            picture.setAccessibilityRole(.image)
            picture.setAccessibilityLabel("Image")
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        // The lightbox keeps the keyboard focus for its own shortcuts.
        override var acceptsFirstResponder: Bool { false }

        /// The image's position in this view, including any part scrolled out of sight.
        fileprivate var imageFrame: CGRect { convert(picture.bounds, from: picture) }
        private var movable: Bool {
            picture.frame.width > contentView.bounds.width + 0.5 || picture.frame.height > contentView.bounds.height + 0.5
        }

        /// Fits the image to a new window size, keeping the same part of it in the middle.
        fileprivate func resize(to size: CGSize, scale: CGFloat) {
            let middle = CGPoint(x: bounds.midX, y: bounds.midY)
            let point = picture.convert(middle, from: self), old = picture.frame.size
            picture.setFrameSize(size)
            magnify(to: scale)
            guard old.width > 0, old.height > 0 else { return }
            let moved = picture.convert(middle, from: self)
            pan(by: CGSize(width: point.x / old.width * size.width - moved.x, height: point.y / old.height * size.height - moved.y))
        }

        fileprivate func magnify(to scale: CGFloat, around anchor: CGPoint? = nil) {
            let anchor = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
            let point = picture.convert(anchor, from: self)
            magnification = scale
            // Put the same point of the image back under the anchor. The clip view centers what already fits.
            let moved = picture.convert(anchor, from: self)
            pan(by: CGSize(width: point.x - moved.x, height: point.y - moved.y))
            documentCursor = movable ? .openHand : nil
        }

        /// Moves the visible part of the image, in the image's own points.
        private func pan(by offset: CGSize) {
            let origin = contentView.bounds.origin
            let proposed = CGRect(origin: CGPoint(x: origin.x + offset.width, y: origin.y + offset.height), size: contentView.bounds.size)
            contentView.scroll(to: contentView.constrainBoundsRect(proposed).origin)
            reflectScrolledClipView(contentView)
        }

        override func layout() {
            super.layout()
            pan(by: .zero)
            documentCursor = movable ? .openHand : nil
        }

        private func zoom(by factor: CGFloat, at event: NSEvent) {
            guard let zoom else { return }
            zoom.set(zoom.scale * factor, around: convert(event.locationInWindow, from: nil))
        }

        override func magnify(with event: NSEvent) { zoom(by: 1 + event.magnification, at: event) }

        /// A two-finger double-tap zooms in, or back to fit.
        override func smartMagnify(with event: NSEvent) {
            guard let zoom else { return }
            zoom.set(zoom.scale == 1 ? 2 : 1, around: convert(event.locationInWindow, from: nil))
        }

        override func scrollWheel(with event: NSEvent) {
            // Trackpads and Magic Mouse report the phases of a gesture. A mouse wheel has none, and only turns one way.
            let wheel = event.phase.isEmpty && event.momentumPhase.isEmpty
            let modified = !event.modifierFlags.isDisjoint(with: [.command, .option, .control])
            let delta = event.scrollingDeltaY
            guard wheel || modified, delta != 0 else {
                // This includes the momentum after a swipe, and a wheel turned sideways with Shift.
                let points: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 20
                pan(by: CGSize(width: -event.scrollingDeltaX * points / magnification, height: -delta * points / magnification))
                return
            }
            if event.hasPreciseScrollingDeltas {
                zoom(by: exp(min(60, max(-60, delta)) / 150), at: event)
            } else {
                // A slow turn reports a fraction of a line. Each notch should still be a visible step.
                zoom(by: pow(1.12, copysign(min(4, max(1, abs(delta))), delta)), at: event)
            }
        }

        override func mouseDown(with event: NSEvent) {
            press = (event.locationInWindow, event.locationInWindow, false)
        }

        override func mouseDragged(with event: NSEvent) {
            guard var press else { return }
            let point = event.locationInWindow
            if !press.drags {
                guard hypot(point.x - press.start.x, point.y - press.start.y) > 3 else { return }
                press.drags = true
                if movable { NSCursor.closedHand.set() }
            }
            // The window measures up from its bottom edge, the image down from its top.
            if movable {
                pan(by: CGSize(width: (press.last.x - point.x) / magnification, height: (point.y - press.last.y) / magnification))
            }
            press.last = point
            self.press = press
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            guard let press, !press.drags else {
                window?.invalidateCursorRects(for: self)
                return
            }
            if !imageFrame.contains(convert(event.locationInWindow, from: nil)) { onClickOutside() }
        }
    }
}
