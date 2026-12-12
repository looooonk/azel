import AppKit
import XCTest

@MainActor
func clickTestWindow(_ window: NSWindow, at point: CGPoint) throws {
    let timestamp = ProcessInfo.processInfo.systemUptime
    func event(_ type: NSEvent.EventType) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: type == .leftMouseDown ? timestamp - 0.01 : timestamp,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0
        ))
    }

    // Install the press as NSApp.currentEvent. Sending straight to the
    // window leaves the previous event active during SwiftUI hit testing.
    NSApp.postEvent(try event(.leftMouseDown), atStart: true)
    let down = try XCTUnwrap(NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast,
                                            inMode: .default, dequeue: true))
    let up = try event(.leftMouseUp)
    // AppKit controls may synchronously track the mouse until they dequeue its release.
    NSApp.postEvent(up, atStart: true)
    NSApp.sendEvent(down)

    // SwiftUI can return immediately. Deliver the release if it is still waiting.
    // Posting converts coordinates through screen space. The round trip can
    // change a fractional Vision hit point by a few floating-point units.
    if let pending = window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false),
       pending.windowNumber == up.windowNumber,
       abs(pending.locationInWindow.x - point.x) < 0.000001,
       abs(pending.locationInWindow.y - point.y) < 0.000001,
       abs(pending.timestamp - up.timestamp) < 0.000001 {
        let release = try XCTUnwrap(window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true))
        NSApp.sendEvent(release)
    }
}

@MainActor
func rightClickTestWindow(_ window: NSWindow, at point: CGPoint) throws {
    for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0))
        NSApp.postEvent(event, atStart: true)
        let queued = try XCTUnwrap(NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
            until: .distantPast, inMode: .default, dequeue: true))
        NSApp.sendEvent(queued)
    }
}
