import Foundation
import XCTest
@testable import AzelMac

/// Measure the longest delay between 1 ms main-actor heartbeats while a
/// local runtime delivers either an image echo or a long turn's final items.
@MainActor
final class EventPerformanceTests: XCTestCase {
    func testImageEcho() async throws { try await receive("image") }
    func testSourceExtraction() async throws { try await receive("sources") }
    func testTurnReplay() async throws { try await receive("turn") }

    private func receive(_ kind: String) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let script = #"""
        import json, sys
        if sys.argv[1] == "image":
            item = {"id":"echo","type":"userMessage","content":[
                {"type":"image","url":"data:image/png;base64," + "A" * 10_485_760}]}
            event = {"method":"item/completed","params":{"threadId":"live","turnId":"t","item":item}}
        elif sys.argv[1] == "sources":
            text = "".join("Read https://example.com/article/%d for notes and common examples.\n" % i for i in range(1200))
            item = {"id":"references","type":"mcpToolCall","server":"research","tool":"read",
                    "result":{"content":[{"type":"text","text":text}]}}
            event = {"method":"item/completed","params":{"threadId":"live","turnId":"t","item":item}}
        else:
            items = [{"id":"log" + str(i), "type":"commandExecution", "command":"pwd",
                      "status":"completed", "aggregatedOutput":"/working/dir"} for i in range(1600)]
            event = {"method":"turn/completed","params":{"threadId":"live",
                     "turn":{"id":"t","status":"completed","items":items}}}
        packet = json.dumps(event)
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            if request["method"] == "deliver":
                print(packet)
            print(json.dumps({"id":request["id"],"result":{}}), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script, kind])
        }
        defer { store.shutdown() }
        let chat = try XCTUnwrap(DesktopSession(["id": "live"], harness: .codex))
        let state = ThreadViewState()
        state.turnID = "t"
        if kind == "turn" {
            state.items = (0..<1_600).map { ChatMessage(id: "log\($0)", role: .tool, text: "", title: "pwd") }
        }
        store.selected = chat
        store.threadStates[chat.id] = state
        store.updateDisplay()
        let peer = try await store.connect(chat.harness)
        var complete = false
        let start = ContinuousClock.now
        let request = Task {
            defer { complete = true }
            _ = try await peer.request("deliver")
        }
        var last = start
        var longest = Duration.zero
        while !complete {
            try await Task.sleep(for: .milliseconds(1))
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        try await request.value
        if kind == "turn" {
            XCTAssertEqual(state.items.count, 1_601)
            XCTAssertEqual(state.items.first?.text, "/working/dir")
            XCTAssertEqual(state.items.last?.role, .separator)
        } else if kind == "sources" {
            XCTAssertEqual(state.activity.sources.providers["research"]?.links.count, 1_200)
        } else {
            XCTAssertEqual(state.items.first?.assets.first?.bytes?.count, 7_864_320)
        }
        print("PERF \(kind) event in \(last - start), largest main actor gap \(longest)")
    }
}
