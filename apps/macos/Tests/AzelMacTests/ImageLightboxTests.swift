import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

/// A pinch or two-finger double-tap, which only the window server can create.
private final class TouchEvent: NSEvent {
    var point = CGPoint.zero
    var amount: CGFloat = 0
    override var locationInWindow: NSPoint { point }
    override var magnification: CGFloat { amount }
}

extension FilePreviewTests {
    /// Opens a 1200 × 800 image, red on its left half and blue on its right, in the lightbox.
    private func openLightbox() async throws -> (window: NSWindow, scroll: ZoomableImage.Scroll) {
        let image = NSImage(size: CGSize(width: 1200, height: 800), flipped: false) { frame in
            NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
            frame.fill()
            NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1).setFill()
            CGRect(x: frame.midX, y: 0, width: frame.midX, height: frame.height).fill()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let view = AssetCards(assets: [TranscriptAsset(address: "shot", mime: "image/png", bytes: png)], cwd: "/")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transcriptImageLightbox()
        let window = window(view, acceptsKeys: true)
        try await settle(window)
        try click(CGPoint(x: 60, y: 389), in: window)
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            try await settle(window, 0.05)
            if let scroll = lightboxScroll(in: window) { return (window, scroll) }
        }
        throw DesktopError("The lightbox never showed its image.")
    }

    private func lightboxScroll(in window: NSWindow) -> ZoomableImage.Scroll? {
        window.contentView.flatMap { descendants(of: $0).lazy.compactMap { $0 as? ZoomableImage.Scroll }.first }
    }

    /// The view under a window location, which AppKit gives its scrolls and pinches.
    private func view(at location: CGPoint, in window: NSWindow) throws -> NSView {
        let host = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(host.hitTest(try XCTUnwrap(host.superview).convert(location, from: nil)))
    }

    /// The point of the image, in its own coordinates, that is drawn at a window location.
    private func imagePoint(_ location: CGPoint, in scroll: ZoomableImage.Scroll) throws -> CGPoint {
        try XCTUnwrap(scroll.documentView).convert(location, from: nil)
    }

    private func scrollEvent(_ dx: Int32, _ dy: Int32, at point: CGPoint, phase: Int64? = nil, flags: CGEventFlags = []) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: phase == nil ? .line : .pixel,
                                          wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
        // An event without a window reports its location on screen, which Core Graphics measures from the top.
        event.location = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        event.flags = flags
        if let phase {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        }
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    func testPinchesAndMouseWheelsZoomAroundThePointer() async throws {
        let (window, scroll) = try await openLightbox()
        defer { window.orderOut(nil) }
        XCTAssertEqual(scroll.magnification, 1)
        let pointer = CGPoint(x: 330, y: 230)
        let target = try imagePoint(pointer, in: scroll)

        let pinch = TouchEvent()
        pinch.point = pointer
        pinch.amount = 0.6
        try view(at: pointer, in: window).magnify(with: pinch)
        scroll.magnify(with: pinch)
        XCTAssertEqual(scroll.magnification, 2.56, accuracy: 0.001)
        var moved = try imagePoint(pointer, in: scroll)
        XCTAssertEqual(moved.x, target.x, accuracy: 1)
        XCTAssertEqual(moved.y, target.y, accuracy: 1)
        try await settle(window, 0.4)
        moved = try imagePoint(pointer, in: scroll)
        XCTAssertEqual(moved.x, target.x, accuracy: 1, "Loading a sharper image must not move it.")
        XCTAssertTrue(try visibleText(in: window, snapshot: "lightbox-pinched").contains { $0.0.contains("256") })

        // A wheel notch away from you zooms in, and one toward you zooms back out.
        let before = scroll.magnification
        scroll.scrollWheel(with: try scrollEvent(0, 1, at: pointer))
        XCTAssertGreaterThan(scroll.magnification, before * 1.05)
        moved = try imagePoint(pointer, in: scroll)
        XCTAssertEqual(moved.x, target.x, accuracy: 1)
        XCTAssertEqual(moved.y, target.y, accuracy: 1)
        scroll.scrollWheel(with: try scrollEvent(0, -1, at: pointer))
        XCTAssertEqual(scroll.magnification, before, accuracy: 0.001)
        for _ in 0..<60 { scroll.scrollWheel(with: try scrollEvent(0, 5, at: pointer)) }
        XCTAssertEqual(scroll.magnification, ImageZoom.range.upperBound)

        // Zoomed out past fit, the image returns to the middle.
        for _ in 0..<60 { scroll.scrollWheel(with: try scrollEvent(0, -5, at: pointer)) }
        XCTAssertEqual(scroll.magnification, ImageZoom.range.lowerBound)
        let document = try XCTUnwrap(scroll.documentView), clip = scroll.contentView
        XCTAssertEqual(clip.bounds.midX, document.frame.midX, accuracy: 0.5)
        XCTAssertEqual(clip.bounds.midY, document.frame.midY, accuracy: 0.5)

        scroll.smartMagnify(with: pinch)
        XCTAssertEqual(scroll.magnification, 1)
        scroll.smartMagnify(with: pinch)
        XCTAssertEqual(scroll.magnification, 2)
    }

    func testScrollingAndDraggingMoveAZoomedImage() async throws {
        let (window, scroll) = try await openLightbox()
        defer { window.orderOut(nil) }
        let clip = scroll.contentView
        let center = CGPoint(x: 365, y: 215)
        func color() throws -> NSColor {
            let image = try bitmap(in: window)
            return try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2 + 60, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        for _ in 0..<2 { scroll.scrollWheel(with: try scrollEvent(0, 4, at: center)) }
        XCTAssertGreaterThan(scroll.magnification, 2)
        try await settle(window)
        XCTAssertGreaterThan(try color().blueComponent, 0.8)

        // Two fingers on a trackpad scroll in both directions without zooming.
        let zoom = scroll.magnification, start = clip.bounds.origin
        for (phase, delta) in [(1, Int32(20)), (2, 60), (4, 0)] as [(Int64, Int32)] {
            try view(at: center, in: window).scrollWheel(with: try scrollEvent(delta, delta, at: center, phase: phase))
        }
        try await settle(window)
        XCTAssertEqual(scroll.magnification, zoom)
        XCTAssertLessThan(clip.bounds.minX, start.x - 10)
        XCTAssertLessThan(clip.bounds.minY, start.y - 10)
        // Holding Command zooms instead.
        scroll.scrollWheel(with: try scrollEvent(0, 40, at: center, phase: 2, flags: .maskCommand))
        XCTAssertGreaterThan(scroll.magnification, zoom)

        // A drag moves the image with the pointer, and isn't a click that closes it.
        let held = try imagePoint(center, in: scroll)
        let drop = CGPoint(x: center.x + 130, y: center.y - 40)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        scroll.mouseDown(with: try mouse(.leftMouseDown, center))
        scroll.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: center.x + 70, y: center.y)))
        scroll.mouseDragged(with: try mouse(.leftMouseDragged, drop))
        scroll.mouseUp(with: try mouse(.leftMouseUp, drop))
        let moved = try imagePoint(drop, in: scroll)
        XCTAssertEqual(moved.x, held.x, accuracy: 1)
        XCTAssertEqual(moved.y, held.y, accuracy: 1)
        try await settle(window)
        XCTAssertNotNil(lightboxScroll(in: window))
        XCTAssertGreaterThan(try color().redComponent, 0.8, "Dragging right brings the left half into view.")

        // Dragging past an edge stops there.
        scroll.mouseDown(with: try mouse(.leftMouseDown, center))
        scroll.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 9_000, y: center.y)))
        scroll.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: 9_000, y: center.y)))
        XCTAssertEqual(clip.bounds.minX, 0, accuracy: 0.5)
    }

    func testOnlyAClickBesideTheImageClosesIt() async throws {
        let (window, scroll) = try await openLightbox()
        defer { window.orderOut(nil) }
        try click(CGPoint(x: 365, y: 215), in: window)
        try await settle(window)
        XCTAssertNotNil(lightboxScroll(in: window))
        try rightClickTestWindow(window, at: CGPoint(x: 20, y: 215))
        try await settle(window)
        XCTAssertTrue(try visibleText(in: window, matching: "Copy image").isEmpty)

        // The zoom keys still work after a click on the image.
        try sendKey(24, "+", to: window)
        try await settle(window)
        XCTAssertEqual(scroll.magnification, 1.25)
        try sendKey(27, "-", to: window)
        try await settle(window)
        try click(CGPoint(x: 20, y: 215), in: window)
        try await settle(window)
        XCTAssertNil(lightboxScroll(in: window))
    }
}
