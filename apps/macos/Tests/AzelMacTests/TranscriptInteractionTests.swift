import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testUserHoverShowsActionsUnderTheBubble() async throws {
        let message = ChatMessage(id: "hover", role: .user, text: "What about now?", title: "", sentAt: Date())
        let window = window(VStack { TranscriptRows(messages: [message], cwd: "/tmp") }
            .padding(16).environmentObject(DesktopPreferences(directory: try directory())), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let bubble = try await renderedCenter("What about now?", in: window)
        let host = try XCTUnwrap(window.contentView)
        let region = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageHoverRegion.Region }.first)
        func hover(_ type: NSEvent.EventType, at point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [],
                                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil,
                                                            eventNumber: 1, trackingNumber: 0, userData: nil))
            if type == .mouseEntered { region.mouseEntered(with: event) } else { region.mouseExited(with: event) }
        }
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Today") })
        XCTAssertTrue(region.bounds.contains(region.convert(bubble, from: nil)))
        try hover(.mouseEntered, at: bubble)
        let footer = try await renderedCenter("Today", in: window, snapshot: "user-message-hover")
        XCTAssertLessThan(footer.y, bubble.y)
        XCTAssertTrue(region.bounds.contains(region.convert(footer, from: nil)))
        try hover(.mouseExited, at: .zero)
        try await settle(window)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Today") })
    }

    func testToolDisclosureSeparatesItsInputAndOutputBelowTheCall() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let call = try XCTUnwrap(ChatMessage.fromItem(["id": "tool", "type": "dynamicToolCall", "tool": "lookup",
            "arguments": ["name": "example"], "contentItems": [["text": "Result goes here"]], "status": "completed"]))
        let window = window(ToolGroup(calls: [call], cwd: "/tmp").padding(16).environmentObject(prefs), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let row = try await renderedCenter("lookup", in: window, where: { $0.y < 390 })
        try click(row, in: window)
        let output = try await renderedCenter("Result goes here", in: window, snapshot: "tool-input-and-output")
        let input = try center("example", in: window)
        XCTAssertLessThan(output.y, input.y)
        XCTAssertLessThan(input.y, row.y)
        try click(row, in: window)
        try await settle(window, 0.3)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Result goes here") })
    }

    func testSwitchingSessionsOnlyRevealsTheSettledTranscriptScrollbar() async throws {
        let store = DesktopStore()
        store.started = true
        let navigation = DesktopNavigation()
        let prefs = DesktopPreferences(directory: try directory())
        let first = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        let second = try XCTUnwrap(DesktopSession(["id": "two"], harness: .claude))
        let history = (0..<60).map { ChatMessage(id: "reply-\($0)", role: .assistant, text: "Passage \($0)", title: "") }
        store.selected = first
        store.messages = history
        let window = window(ChatWorkspace(inspector: navigation.inspector).environmentObject(store)
            .environmentObject(prefs).environmentObject(navigation))
        defer { window.orderOut(nil) }
        func transcript() throws -> NSScrollView {
            let probes = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? TranscriptScrollPosition.Probe }
            XCTAssertEqual(probes.count, 1)
            return try XCTUnwrap(probes.first?.enclosingScrollView)
        }
        func knobContrast(_ scroll: NSScrollView) throws -> CGFloat {
            let image = try bitmap(in: window)
            let host = try XCTUnwrap(window.contentView)
            let scroller = try XCTUnwrap(scroll.verticalScroller)
            func gray(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
                let point = host.convert(CGPoint(x: x, y: y), from: scroller)
                let px = Int(point.x / host.bounds.width * CGFloat(image.pixelsWide))
                let py = Int((host.isFlipped ? point.y : host.bounds.height - point.y) / host.bounds.height * CGFloat(image.pixelsHigh))
                return image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)?.redComponent ?? 0
            }
            return stride(from: 18, to: scroller.bounds.height - 2, by: 2).map { y in
                abs(gray(scroller.bounds.midX, y) - gray(-4, y))
            }.max() ?? 0
        }
        try await settle(window, 0.4)
        for session in [second, first] {
            store.selected = session
            store.messages = Array(history.prefix(40))
            store.loading = true
            try await settle(window, 0.05)
            let scroll = try transcript()
            scroll.scrollerStyle = .legacy
            let scroller = try XCTUnwrap(scroll.verticalScroller)
            // A visible marker makes this check independent of the system knob's idle fade.
            let marker = NSBox(frame: scroller.bounds)
            marker.boxType = .custom
            marker.borderWidth = 0
            marker.fillColor = .white
            marker.autoresizingMask = [.width, .height]
            scroller.addSubview(marker)
            try await settle(window, 0.03)
            XCTAssertLessThan(try knobContrast(scroll), 0.02)
            store.messages = history
            store.loading = false
            try await settle(window, 0.5)
            XCTAssertTrue(scroll === (try transcript()))
            XCTAssertGreaterThan(try knobContrast(scroll), 0.03)
            let doc = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(scroll.documentVisibleRect.maxY, doc.bounds.maxY, accuracy: 2)
        }
    }
}
