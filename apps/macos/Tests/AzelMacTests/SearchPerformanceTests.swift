import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testNavigatingLocalSearchResults() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for count in [150, 4_000] {
            let store = DesktopStore { source in
                RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
            }
            defer { store.shutdown() }
            store.sessions = try (0..<count).map { i in
                try XCTUnwrap(DesktopSession(["id": "\(i)", "name": "Investigate scroll performance for page \(i)",
                                              "cwd": "/tmp/Research", "updatedAt": 1_780_000_000 - i * 60],
                                             harness: .codex))
            }
            let view = ChatSearch(initial: .chats).environment(store).environment(DesktopNavigation())
                .environment(DesktopPreferences(directory: try directory()))
            let window = window(view, size: CGSize(width: 700, height: 430), acceptsKeys: true)
            defer { window.orderOut(nil) }
            try await settle(window)
            let field = try XCTUnwrap(window.firstResponder as? NSTextView)
            field.insertText("scroll", replacementRange: field.selectedRange())
            try await settle(window, 0.4)
            var frames = WorkspacePerformanceTests.Frames()
            for _ in 0..<40 {
                let start = ContinuousClock.now
                try sendKey(125, "\u{f701}", to: window)
                drawFrame(window)
                let elapsed = ContinuousClock.now - start
                frames.times.append(Double(elapsed.components.seconds) * 1e3 + Double(elapsed.components.attoseconds) / 1e15)
                await Task.yield()
            }
            frames.report("search, \(count) chats")
            try sendKey(36, "\r", to: window)
            XCTAssertEqual(store.selected?.threadID, "40")
        }
    }
}
