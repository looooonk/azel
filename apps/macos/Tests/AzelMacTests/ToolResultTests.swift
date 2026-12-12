import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension TranscriptTests {
    func testToolErrorsAndStructuredResultsRemainReadableAfterReopening() throws {
        let results: [JSONObject] = [
            ["id": "bad", "type": "mcpToolCall", "tool": "Fetch", "status": "failed",
             "error": ["message": "No document selected"]],
            ["id": "table", "type": "mcpToolCall", "tool": "Sum", "status": "completed",
             "result": ["structuredContent": ["total": 7], "_meta": ["hidden": "metadata"]]],
            ["id": "both", "type": "mcpToolCall", "tool": "List", "status": "completed",
             "result": ["content": [["type": "text", "text": "First"],
                                     ["type": "resource", "resource": ["text": "Second"]]],
                        "structuredContent": ["more": "data"]]],
            ["id": "status", "type": "dynamicToolCall", "tool": "Update", "status": "completed", "success": false,
             "contentItems": [["type": "inputText", "text": "Could not update"]]],
            ["id": "picture", "type": "imageGeneration", "status": "failed", "failure": ["type": "usageLimitExceeded"]],
            ["id": "queries", "type": "webSearch", "query": "First",
             "action": ["type": "search", "queries": ["First", "Second"]]]
        ]
        let turn: JSONObject = ["id": "turn", "items": results, "status": "failed", "durationMs": 4_000]
        let messages = ThreadHistory(["turns": [turn]]).items
        let streamed = results.compactMap { raw in
            RuntimeItems(method: "item/completed", params: ["item": raw],
                         activity: ConversationActivity(), cwd: nil).messages.first
        }
        XCTAssertEqual(streamed, Array(messages.dropLast()))
        XCTAssertEqual(messages.count, 7)
        XCTAssertEqual(messages[0].text, "No document selected")
        let json = try JSONSerialization.jsonObject(with: Data(messages[1].text.utf8)) as? [String: Int]
        XCTAssertEqual(json, ["total": 7])
        XCTAssertEqual(messages[2].text, "First\nSecond")
        XCTAssertEqual(messages[3].toolStatus, "failed")
        XCTAssertEqual(messages[3].text, "Could not update")
        XCTAssertTrue(messages[4].text.contains("limit"))
        XCTAssertEqual(messages[5].text, "First\nSecond")
        XCTAssertEqual(messages[6].text, "Failed · Took 4s")
    }
}

extension FilePreviewTests {
    func testFailedReadOpensTheErrorInsteadOfOnlyLinkingTheMissingFile() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let item: JSONObject = ["id": "read", "type": "commandExecution", "command": "cat Missing.swift",
                                "status": "failed", "aggregatedOutput": "No such file or directory",
                                "commandActions": [["type": "read", "name": "Missing.swift", "path": "/tmp/Missing.swift"]]]
        let message = try XCTUnwrap(ChatMessage.fromItem(item))
        let view = TranscriptRows(messages: [message], cwd: "/tmp").padding().environment(prefs)
            .environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 410, height: 340))
        defer { window.orderOut(nil) }
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "failed-file-group")
        let button = try XCTUnwrap(labels.first { $0.0.contains("File read failed") })
        try click(button.1, in: window)
        try click(await renderedCenter("Missing.swift", in: window), in: window)
        try await settle(window)
        let output = try visibleText(in: window, snapshot: "failed-file-output")
        XCTAssertTrue(output.contains { $0.0.contains("No such file") })
    }
}
