import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testInspectorLongActiveTask() async throws {
        let benchmark = ProcessInfo.processInfo.environment["AZEL_PERF"] == "1"
        let count = benchmark ? 500 : 125
        let prefs = DesktopPreferences(directory: try directory())
        let agent = DesktopAgent(id: "worker", summary: "Check all of the modules.")
        var messages: [ChatMessage] = []
        for step in 0..<count {
            messages.append(ChatMessage(id: "tool\(step)", role: .tool, text: "result", title: "Command", toolKind: .command))
            messages.append(ChatMessage(id: "note\(step)", role: .assistant,
                                        text: "Step \(step) reviewed **all** results for `Store.swift`.", title: "Azel"))
        }
        let start = ContinuousClock.now
        let view = SubagentTranscript(agent: agent, turns: TranscriptTurn.partition(messages, splittingAtRequests: true),
                                       cwd: "/tmp", error: nil)
        let window = window(view.environment(DesktopStore()).environment(prefs), size: CGSize(width: 390, height: 520))
        defer { window.orderOut(nil) }
        let content = try XCTUnwrap(window.contentView)
        for _ in 0..<3 { try await settle(window, 0.001) }
        let elapsed = ContinuousClock.now - start
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        func notes() -> [DocumentTextView] {
            descendants(of: content).compactMap { $0 as? DocumentTextView }.filter { $0.string.hasPrefix("Step ") }
        }
        let initial = notes()
        print("PERF inspector \(count) steps \(elapsed), \(initial.count) native text views")
        XCTAssertTrue(initial.contains { $0.string.hasPrefix("Step 0 ") && !$0.visibleRect.isEmpty })
        XCTAssertLessThan(initial.count, 55)

        for fraction: CGFloat in [0.5, 1, 0] {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            let y = (clip.documentRect.height - clip.bounds.height) * (clip.isFlipped ? fraction : 1 - fraction)
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.25)
            let rows = notes()
            let visible = rows.filter { !$0.visibleRect.isEmpty }.map(\.string)
            XCTAssertFalse(visible.isEmpty, "at \(fraction)")
            XCTAssertLessThan(rows.count, 65)
            if fraction == 1 {
                XCTAssertTrue(visible.contains { $0.hasPrefix("Step \(count - 1) ") }, "\(visible)")
            } else if fraction == 0 {
                XCTAssertTrue(visible.contains { $0.hasPrefix("Step 0 ") }, "\(visible)")
            }
        }
    }
}
