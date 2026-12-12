import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testScrollingAwayAndBackKeepsExpandedWorkAndCommandOutput() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = false
        let store = DesktopStore()
        let call = try XCTUnwrap(ChatMessage.fromItem(["id": "command", "type": "commandExecution", "command": "listing",
                                                       "aggregatedOutput": "report.txt", "status": "completed"]))
        store.messages = WorkspacePerformanceTests.transcript(turns: 24) + [
            ChatMessage(id: "question", role: .user, text: "Check the folder.", title: "You"),
            call,
            ChatMessage(id: "answer", role: .assistant, text: "One file.", title: "Azel"),
            ChatMessage(id: "finish", role: .separator, text: "Took 17s", title: "")
        ]
        let window = window(TranscriptView().environment(store).environment(prefs).environment(\.desktopMotion, nil),
                            size: CGSize(width: 900, height: 600))
        defer { window.orderOut(nil) }
        try await settle(window, 0.35)
        let content = try XCTUnwrap(window.contentView)
        let probe = try XCTUnwrap(descendants(of: content).compactMap { $0 as? TranscriptScrollPosition.Probe }.first)
        let scroll = try XCTUnwrap(probe.enclosingScrollView)
        let clip = scroll.contentView

        func hasOutput() -> Bool { descendants(of: content).contains { $0 is ToolOutputText.Pane } }
        func jump(toTop: Bool) async throws {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            let y = (clip.isFlipped == toTop) ? 0 : clip.documentRect.height - clip.bounds.height
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.35)
        }
        for text in ["Worked for 17s", "Ran a command", "listing"] {
            try click(try await renderedCenter(text, in: window), in: window)
            try await settle(window, 0.2)
        }
        XCTAssertTrue(hasOutput())
        try await jump(toTop: true)
        XCTAssertFalse(hasOutput(), "Offscreen output should release its native views")
        XCTAssertFalse(probe.turnWindow?.isLaidOut("question") == true)
        let before = clip.documentRect.height
        try await jump(toTop: false)
        XCTAssertTrue(hasOutput(), "The same command should still be open")
        XCTAssertEqual(clip.documentRect.height, before, accuracy: 1)
        try click(try await renderedCenter("listing", in: window), in: window)
        try await settle(window, 0.2)
        XCTAssertFalse(hasOutput())
    }
}
