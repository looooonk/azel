import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testCollapsedRequestKeepsTrailingLinkDefinitionsAndExpandsAllRows() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        prefs.textSize = 12
        let items = (1...90).map { "- Step number \($0)" }.joined(separator: "\n")
        let message = ChatMessage(id: "u", role: .user,
                                  text: "[View notes][source]\n\n" + items + "\n\n[source]: output.txt",
                                  title: "You")
        var opened: PreviewFile?
        let view = ScrollView { VStack { TranscriptRows(messages: [message], cwd: root.path) } }
            .padding(10).environment(prefs).environment(\.desktopMotion, nil)
            .environment(\.openTranscriptFile, { opened = $0 })
        let window = window(view, size: CGSize(width: 430, height: 440), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func texts() -> [DocumentTextView] {
            descendants(of: host).compactMap { $0 as? DocumentTextView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        }

        try click(await renderedCenter("View notes", in: window, snapshot: "large-request-collapsed"), in: window)
        try await settle(window)
        XCTAssertEqual(opened, PreviewFile(url: root.appendingPathComponent("output.txt")))
        XCTAssertLessThan(texts().count, 50)
        try click(await renderedCenter("Show more", in: window), in: window)
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try await settle(window, 0.05)
        } while texts().count < 91 && ContinuousClock.now < deadline
        let last = try XCTUnwrap(texts().first { $0.string == "Step number 90" })
        let scroll = try XCTUnwrap(last.enclosingScrollView)
        let clip = scroll.contentView
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: 5_000)).origin)
        scroll.reflectScrolledClipView(clip)
        try await settle(window)
        XCTAssertFalse(last.visibleRect.isEmpty)
        try click(await renderedCenter("Show less", in: window, snapshot: "large-request-expanded"), in: window)
        _ = try await renderedCenter("Show more", in: window)
        XCTAssertLessThan(texts().count, 50)
    }
}

extension FilePreviewTests {
    func testLongLinkInShortRequestDoesNotHideFollowingParagraph() async throws {
        let root = try directory()
        let url = "https://example.com/" + String(repeating: "x", count: 1700)
        let text = "[Docs](\(url))\n\nRead the next paragraph.\nOne more line."
        XCTAssertGreaterThan(TranscriptSegments.split(text).count, 1)
        let message = ChatMessage(id: "u", role: .user, text: text, title: "You")
        let view = ScrollView { VStack { TranscriptRows(messages: [message], cwd: root.path) } }
            .environment(DesktopPreferences(directory: root))
        let window = window(view)
        defer { window.orderOut(nil) }
        _ = try await renderedCenter("One more line", in: window)
        XCTAssertTrue(try visibleText(in: window, matching: "Show more").isEmpty)
    }
}
