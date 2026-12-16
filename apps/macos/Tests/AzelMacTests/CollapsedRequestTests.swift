import AppKit
import Markdown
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

    func testNarrowPreviewKeepsTheLineThatSetsTheWidthBelowTheFold() {
        let items = (1...24).map { n in
            "- Section \(n)\n  - Small\n  - Narrow"
        }.joined(separator: "\n")
        let source = items + "\n- " + String(repeating: "A longer line. ", count: 10)
        let document = Document(parsing: source)
        let preview = RequestPreview.trim(document, font: NSFont.systemFont(ofSize: 15))
        XCTAssertTrue(preview.hasSameStructure(as: document))
    }

    func testCollapsedRequestSharesThePreviewLimitAcrossNestedLists() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.textSize = 12
        let line = String(repeating: "This sentence fills the bubble. ", count: 5)
        let text = (1...24).map { n in
            "- Section \(n)\n  - First \(n)\n  - Second \(n)\(n == 1 ? line : "")\n  - Third \(n)"
        }.joined(separator: "\n")
        let message = ChatMessage(id: "nested", role: .user, text: text, title: "You")
        let view = ScrollView { VStack { TranscriptRows(messages: [message], cwd: "/tmp") } }
            .padding(10).environment(prefs).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 450, height: 450), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func rows() -> [DocumentTextView] {
            descendants(of: host).compactMap { $0 as? DocumentTextView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        }
        let button = try await renderedCenter("Show more", in: window)
        let preview = rows()
        XCTAssertLessThanOrEqual(preview.count, 20) // 220 points at 12 pt, including a spare line.
        XCTAssertTrue(preview.contains { $0.string == "Section 1" })
        XCTAssertTrue(preview.contains { $0.string == "Third 2" })
        try click(button, in: window)
        let deadline = ContinuousClock.now + .seconds(5)
        while rows().count < 96 && ContinuousClock.now < deadline { try await settle(window, 0.05) }
        XCTAssertEqual(rows().count, 96)
        XCTAssertTrue(rows().contains { $0.string == "Third 24" })
        XCTAssertTrue(rows().contains { $0.string == "First 1" })
    }
}
