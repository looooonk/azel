import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testShortDividerDragsChangeTheWorkspaceByExactlyTheDragDistance() async throws {
        let store = DesktopStore()
        store.started = true
        let navigation = DesktopNavigation()
        navigation.sidebar = true
        let prefs = DesktopPreferences(directory: try directory())
        let root = WorkspaceView().environment(store).environment(navigation).environment(prefs)
        let window = window(root, size: CGSize(width: 1_120, height: 560), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.first)
        func frame() -> CGRect { editor.convert(editor.bounds, to: nil) }
        func drag(from x: CGFloat, by distance: CGFloat, clicks: Int = 1) async throws {
            let events: [NSEvent.EventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp]
            for (index, type) in events.enumerated() {
                let point = CGPoint(x: x + distance * min(1, CGFloat(index) / 2), y: 220)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1))
                window.sendEvent(event)
            }
            try await settle(window)
        }

        let initial = frame()
        try await drag(from: 286, by: 4)
        XCTAssertEqual(frame().midX - initial.midX, 2, accuracy: 0.6)
        try await drag(from: 292.5, by: -4)
        XCTAssertEqual(frame().midX, initial.midX, accuracy: 0.6)
        navigation.inspector.open(.sources)
        try await settle(window, 0.3)
        let docked = frame()
        let divider = 289 + (1_120 - 289) / 2.0 - 0.5
        try await drag(from: divider + 2, by: 4)
        XCTAssertEqual(frame().maxX - docked.maxX, 4, accuracy: 0.6)
        try await drag(from: divider + 4, by: 28)
        XCTAssertEqual(frame().maxX - docked.maxX, 32, accuracy: 0.6)
        try await drag(from: divider + 32, by: 0, clicks: 2)
        XCTAssertEqual(frame().maxX, docked.maxX, accuracy: 0.6)
    }
}
