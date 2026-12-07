import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testToolOutputThatTogglesTheScrollerKeepsTheTranscriptColumnInPlace() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let store = DesktopStore()
        let output = (1...12).map { "file-\($0)" }.joined(separator: "\n")
        let call = try XCTUnwrap(ChatMessage.fromItem(["id": "command", "type": "commandExecution", "command": "listing",
                                                       "aggregatedOutput": output, "status": "completed"]))
        store.messages = [call, ChatMessage(id: "reply", role: .assistant, text: "Marker sentence for alignment", title: "")]
        let window = window(TranscriptView().environmentObject(store).environmentObject(prefs), size: CGSize(width: 900, height: 300))
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        // The Always scroll bar setting, or a connected mouse, gives the scroller its own lane.
        scroll.scrollerStyle = .legacy
        try await settle(window, 0.3)
        let scroller = try XCTUnwrap(scroll.verticalScroller)
        let resting = try await renderedCenter("Marker sentence", in: window)
        XCTAssertTrue(scroller.isHidden)

        try click(try await renderedCenter("listing", in: window, where: { $0.y > resting.y }), in: window)
        try await settle(window, 0.4)
        XCTAssertFalse(scroller.isHidden)
        let opened = try await renderedCenter("Marker sentence", in: window)
        XCTAssertEqual(opened.x, resting.x, accuracy: 2)

        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await settle(window)
        try click(try await renderedCenter("listing", in: window), in: window)
        try await settle(window, 0.4)
        XCTAssertTrue(scroller.isHidden)
        let closed = try await renderedCenter("Marker sentence", in: window)
        XCTAssertEqual(closed.x, resting.x, accuracy: 2)
    }
}

final class TranscriptColumnTests: XCTestCase {
    func testColumnCentersUnderTheComposerWithoutReachingUnderTheScroller() {
        let wide = TranscriptColumn(viewport: 900, gutter: 17)
        XCTAssertEqual(wide.width, 784)
        XCTAssertEqual(wide.leading, 58, "Centered in the whole viewport, like the composer.")

        let snug = TranscriptColumn(viewport: 810, gutter: 17)
        XCTAssertEqual(snug.width, 784)
        XCTAssertEqual(snug.leading + snug.width, 793, "Pushed left just enough to clear the scroller.")

        let narrow = TranscriptColumn(viewport: 600, gutter: 17)
        XCTAssertEqual(narrow.width, 583)
        XCTAssertEqual(narrow.leading, 0)

        let overlay = TranscriptColumn(viewport: 600, gutter: 0)
        XCTAssertEqual(overlay.width, 600)
        XCTAssertEqual(overlay.leading, 0)
    }
}

extension FilePreviewTests {
    func testCollapsingToolGroupNeverDrawsOverTheReplyBelow() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let calls = try (1...6).map { index in
            try XCTUnwrap(ChatMessage.fromItem(["id": "call-\(index)", "type": "commandExecution", "command": "step\(index)",
                                                "aggregatedOutput": "", "status": "completed"]))
        }
        let reply = ChatMessage(id: "reply", role: .assistant, text: "Marker sentence for alignment", title: "")
        let rows = VStack(alignment: .leading, spacing: 18) { TranscriptRows(messages: calls + [reply], cwd: "/tmp") }
            .padding(16).environmentObject(prefs).environment(\.desktopMotion, .linear(duration: 2))
        let window = window(rows, size: CGSize(width: 600, height: 400))
        defer { window.orderOut(nil) }
        let expanded = try await renderedCenter("Marker sentence", in: window)
        XCTAssertNotNil(try visibleText(in: window).first { $0.0.contains("step6") })

        try click(try center("Ran commands", in: window), in: window)
        try await settle(window, 1)
        let text = try visibleText(in: window, snapshot: "tool-group-collapsing")
        let marker = try XCTUnwrap(text.first { $0.0.contains("Marker sentence") }?.1)
        XCTAssertGreaterThan(marker.y, expanded.y + 20, "The reply is moving up.")
        // Window coordinates grow upward. Any step still visible stays above the reply.
        for (label, point) in text where label.contains("step") {
            XCTAssertGreaterThan(point.y, marker.y + 12, "\(label) overlaps the reply")
        }
    }
}
