import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class RuntimeEventsTests: XCTestCase {
    /// A request left unanswered would leave the runtime waiting, so each one that can't become a prompt needs a reply.
    func testRequestsThatCannotBecomePromptsAreAnswered() async throws {
        let script = #"""
        import json, sys
        replies = []
        for line in sys.stdin:
            packet = json.loads(line)
            if "id" not in packet:
                continue
            if packet.get("method") == "inspect":
                print(json.dumps({"id": packet["id"], "result": {"replies": replies}}), flush=True)
            elif "method" in packet:
                print(json.dumps({"id": packet["id"], "result": {}}), flush=True)
            elif "error" in packet:
                replies.append(f"{packet['id']}: {packet['error']['code']} {packet['error']['message']}")
            else:
                replies.append(f"{packet['id']}: {json.dumps(packet['result'])}")
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        let peer = try await store.connect(.codex)
        store.titleRequests["hidden"] = CodexTitleRequest(target: "codex/chat")

        // None of these name a conversation that could show a prompt. The more specific answer comes first.
        let requests: [(id: String, method: String, params: JSONObject)] = [
            ("method", "item/unknown/request", [:]),
            ("choices", "item/commandExecution/requestApproval", ["availableDecisions": [String]()]),
            ("questions", "item/tool/requestUserInput", ["questions": [["id": "untitled"]]]),
            ("thread", "item/permissions/requestApproval", ["permissions": ["network": true]]),
            ("title", "item/commandExecution/requestApproval", ["threadId": "hidden"]),
            ("size", RuntimePacketLimit.notification, [:]),
        ]
        for request in requests {
            store.receive(["id": request.id, "method": request.method, "params": request.params], from: .codex)
        }

        XCTAssertTrue(store.approvals.isEmpty)
        XCTAssertEqual(store.notice, "Codex: \(RuntimePacketLimit.explanation)")
        let replies = try await peer.request("inspect")["replies"] as? [String]
        XCTAssertEqual(replies, [
            "method: -32601 This desktop client does not support item/unknown/request.",
            "choices: -32602 The runtime offered no supported approval options. No access was granted.",
            #"questions: {"answers": {}}"#,
            "thread: -32602 A conversation ID is required.",
            "title: -32603 Title requests cannot use tools.",
            "size: -32603 \(RuntimePacketLimit.explanation)",
        ])
    }

    func testOutputWithoutAnItemStartAddsTheMatchingMessage() throws {
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        let state = ThreadViewState()
        store.threadStates[chat.id] = state
        for method in ["item/agentMessage/delta", "item/plan/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta"] {
            store.receive(["method": method, "params": ["threadId": chat.threadID, "itemId": method, "delta": "text"]], from: .codex)
        }
        XCTAssertEqual(state.items, [
            ChatMessage(id: "item/agentMessage/delta", role: .assistant, text: "text", title: "Azel"),
            ChatMessage(id: "item/plan/delta", role: .assistant, text: "text", title: "Azel"),
            ChatMessage(id: "item/commandExecution/outputDelta", role: .tool, text: "text", title: "Output", toolStatus: "inProgress"),
            ChatMessage(id: "item/fileChange/outputDelta", role: .tool, text: "text", title: "Output", toolStatus: "inProgress"),
        ])
    }

    func testEphemeralThreadsStayOutOfTheChatList() {
        let store = DesktopStore()
        func start(_ id: String, ephemeral: Bool) {
            let thread: JSONObject = ["id": id, "ephemeral": ephemeral]
            store.receive(["method": "thread/started", "params": ["thread": thread]], from: .codex)
        }
        start("side", ephemeral: true)
        XCTAssertTrue(store.sessionIndex.isEmpty)
        XCTAssertTrue(store.sessions.isEmpty)
        start("chat", ephemeral: false)
        XCTAssertEqual(Array(store.sessionIndex.keys), ["codex/chat"])
        XCTAssertEqual(store.sessions.map(\.id), ["codex/chat"])
    }

    func testOnlyAnErrorThatEndsRetriesReachesTheTranscript() throws {
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        let state = ThreadViewState()
        store.threadStates[chat.id] = state
        func report(_ text: String, willRetry: Bool) {
            let params: JSONObject = ["threadId": chat.threadID, "turnId": "turn", "error": ["message": text], "willRetry": willRetry]
            store.receive(["method": "error", "params": params], from: .codex)
        }
        report("Reconnecting", willRetry: true)
        XCTAssertTrue(state.items.isEmpty)
        report("Disconnected", willRetry: false)
        XCTAssertEqual(state.items, [ChatMessage(id: "turn-error", role: .system, text: "Disconnected", title: "Runtime error")])
    }

    func testTurnStartWithoutAnIDKeepsTheRunningTurn() throws {
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        let state = ThreadViewState()
        store.sessionIndex[chat.id] = chat
        store.threadStates[chat.id] = state
        func start(_ turn: JSONObject) {
            store.receive(["method": "turn/started", "params": ["threadId": chat.threadID, "turn": turn] as JSONObject], from: .codex)
        }
        start(["id": "first", "startedAt": 10.0])
        let activity: JSONObject = ["threadId": chat.threadID, "turnId": "first", "activity": ["type": "toolInput"]]
        store.receive(["method": "turn/modelActivity", "params": activity], from: .codex)
        let listed = store.sessionIndex[chat.id]

        start(["startedAt": 20.0])
        XCTAssertEqual(state.turnID, "first")
        XCTAssertEqual(state.liveTurnStarted, Date(timeIntervalSince1970: 10))
        XCTAssertEqual(state.activeLabel, "Preparing a tool call")
        XCTAssertEqual(store.sessionIndex[chat.id], listed)

        start(["id": "second", "startedAt": 30.0])
        XCTAssertEqual(state.turnID, "second")
        XCTAssertEqual(state.liveTurnStarted, Date(timeIntervalSince1970: 30))
        XCTAssertEqual(state.activeLabel, "Working")
    }
}
