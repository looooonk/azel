import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    /// Return overlapping pages and an invalid cursor cycle from one provider.
    private static let pages = #"""
    import json, sys
    reads = 0
    for line in sys.stdin:
        packet = json.loads(line)
        if "id" not in packet: continue
        result = {}
        if packet["method"] == "thread/list":
            reads += 1
            params = packet["params"]
            if sys.argv[1] == "codex" and params.get("archived"):
                result = {"data":[{"id":"one","name":"First archived chat","updatedAt":125}],"nextCursor":"second"}
                if "cursor" in params:
                    result["data"].append({"id":"two","name":"Earlier conversation","updatedAt":62})
            elif sys.argv[1] == "claude" and params.get("searchTerm") == "paper":
                if params.get("cursor") == "older":
                    result = {"data":[{"id":"two","name":"Second draft","updatedAt":30}]}
                else:
                    result = {"data":[{"id":"one","name":"First draft","updatedAt":98}],"nextCursor":"older"}
            else:
                result = {"data":[]}
        if packet["method"] == "reads":
            result = {"count":reads}
        print(json.dumps({"id": packet["id"], "result":result}), flush=True)
    """#

    private func searchStore() -> DesktopStore {
        DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.pages, source.rawValue])
        }
    }

    func testArchiveSearchLoadsLaterMatchesOnlyWhenRequested() async throws {
        let store = searchStore()
        defer { store.shutdown() }
        let view = ChatSearch(initial: .archive).environment(store).environment(DesktopNavigation())
            .environment(DesktopPreferences(directory: try directory()))
        let window = window(view, size: CGSize(width: 700, height: 430), acceptsKeys: true)
        defer { window.orderOut(nil) }
        _ = try await renderedCenter("First archived chat", in: window)
        let more = try await renderedCenter("Show more chats", in: window)
        let peer = try await store.connect(.codex)
        let before = try await peer.request("reads")
        XCTAssertEqual(before["count"] as? Int, 1)
        try click(more, in: window)
        _ = try await renderedCenter("Earlier conversation", in: window)
        XCTAssertEqual(try visibleText(in: window, matching: "First archived chat").count, 1)
        XCTAssertTrue(try visibleText(in: window, matching: "Show more chats").isEmpty)
        for source in Harness.allCases {
            let peer = try await store.connect(source)
            let status = try await peer.request("reads")
            XCTAssertEqual(status["count"] as? Int, source == .codex ? 2 : 1)
        }
    }

    func testScrollingSearchResultsUnderAStationaryPointerKeepsKeyboardSelection() {
        var selection = SearchSelection()
        let pointer = CGPoint(x: 100, y: 120)
        let ids = (0..<50).map(String.init)
        for index in 0..<40 {
            selection.move(1, through: ids, pointer: pointer)
            selection.hover(ids[index], pointer: pointer)
        }
        XCTAssertEqual(selection.id, "40")

        let moved = CGPoint(x: 101, y: 120)
        selection.hover("35", pointer: moved)
        XCTAssertEqual(selection.id, "35")
        selection.move(-1, through: ids, pointer: moved)
        XCTAssertEqual(selection.id, "34")
    }

    func testChatSearchUsesKeyboardToPageAndDiscardsTheCursorOnANewQuery() async throws {
        let store = searchStore()
        defer { store.shutdown() }
        let view = ChatSearch(initial: .chats).environment(store).environment(DesktopNavigation())
            .environment(DesktopPreferences(directory: try directory()))
        let window = window(view, size: CGSize(width: 700, height: 430), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("paper", replacementRange: field.selectedRange())
        _ = try await renderedCenter("First draft", in: window)
        _ = try await renderedCenter("Show more chats", in: window)
        try sendKey(125, "\u{f701}", to: window)
        try await settle(window)
        try sendKey(36, "\r", to: window)
        _ = try await renderedCenter("Second draft", in: window)
        XCTAssertTrue(try visibleText(in: window, matching: "Show more chats").isEmpty)
        field.insertText(" revised", replacementRange: field.selectedRange())
        _ = try await renderedCenter("No matches", in: window)
        XCTAssertTrue(try visibleText(in: window, matching: "draft").isEmpty)
    }
}
