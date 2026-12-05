import Foundation
import XCTest
@testable import AzelMac

final class DesktopRuntimeTests: XCTestCase {
    @MainActor func testSmallFragmentedRepliesAndInterleavedApprovalReachCorrectCaller() async throws {
        // The first JSON packet is split across writes and the second arrives in
        // the same read as an approval. A reader waiting for 64 KiB deadlocks.
        let script = #"""
        import json, os, sys
        def send(obj):
            line = json.dumps(obj) + "\n"
            sys.stdout.write(line[:4]); sys.stdout.flush()
            sys.stdout.write(line[4:]); sys.stdout.flush()
        for line in sys.stdin:
            message = json.loads(line)
            if message.get("method") == "first":
                send({"id": "approval", "method": "item/fileChange/requestApproval", "params": {"threadId": "t"}})
                send({"id": message["id"], "result": {"n": 1, "inheritedEnvironment": os.getenv("PATH") == message["params"]["expectedPath"]}})
            elif message.get("id") == "approval":
                send({"method": "approvalReceived", "params": message["result"]})
            elif message.get("method") == "quit":
                break
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", script])
        let approval = expectation(description: "Server receives the user's response")
        peer.onMessage = { message in
            if message["method"] as? String == "approvalReceived" {
                XCTAssertEqual((message["params"] as? JSONObject)?["decision"] as? String, "decline")
                approval.fulfill()
            } else if let id = message["id"] {
                try? peer.write(["id": id, "result": ["decision": "decline"]])
            }
        }
        try peer.launch()
        defer { peer.shutdown() }
        let first = try await peer.request("first", ["expectedPath": ProcessInfo.processInfo.environment["PATH"] ?? ""])
        XCTAssertEqual(first["inheritedEnvironment"] as? Bool, true)
        XCTAssertEqual(first["n"] as? Int, 1)
        await fulfillment(of: [approval], timeout: 5)
        do { _ = try await peer.request("quit"); XCTFail("The outstanding call must fail on EOF") }
        catch { XCTAssertTrue(error.localizedDescription.contains("disconnected")) }
    }

    @MainActor func testStreamCompletionReconcilesOnlyTheOwningConversation() throws {
        let store = DesktopStore()
        let thread = try XCTUnwrap(DesktopSession(["id": "same"], harness: .codex))
        store.selected = thread
        let state = ThreadViewState()
        store.threadStates[thread.id] = state
        func notify(_ method: String, _ fields: JSONObject, from harness: Harness = .codex) {
            var params = fields
            params["threadId"] = thread.threadID
            store.receive(["method": method, "params": params], from: harness)
        }
        notify("turn/started", ["turn": ["id": "turn"]])
        notify("item/agentMessage/delta", ["itemId": "m", "delta": "wrong client"], from: .claude)
        notify("item/agentMessage/delta", ["itemId": "m", "delta": "part"])
        notify("item/completed", ["item": ["type": "agentMessage", "id": "m", "text": "complete"]])
        notify("turn/completed", ["turn": ["id": "turn", "status": "completed", "durationMs": 780]])
        XCTAssertEqual(store.messages.map(\.text), ["complete", "Took 780ms"])
        XCTAssertFalse(store.busy)
    }

    @MainActor func testResolvedApprovalCannotSubmitTheNextCommand() {
        let store = DesktopStore()
        let source = Harness.codex
        store.peers[source] = RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        for id in ["first", "second"] {
            store.handleRequest(id: id, method: "item/commandExecution/requestApproval",
                                params: ["threadId": "one", "command": id], from: source)
        }
        let oldID = store.approval?.id
        store.receive(["method": "serverRequest/resolved", "params": ["requestId": "first"]], from: source)
        XCTAssertEqual(store.approval?.id, "codex:second")
        store.answer(oldID ?? "", choice: "accept")
        XCTAssertEqual(store.approval?.id, "codex:second")
        XCTAssertEqual(store.approvals.count, 1)
    }

    func testReadingAnotherWritersSnapshotDoesNotAcquireItsRunningTurn() {
        let state = ThreadViewState()
        let snapshot: JSONObject = ["turns": [["id": "busy", "status": "inProgress"]]]
        state.applyHistory(snapshot)
        XCTAssertNil(state.turnID)
        state.applyHistory(snapshot, subscribed: true)
        XCTAssertEqual(state.turnID, "busy")
        state.applyHistory(["turns": []], subscribed: true)
        XCTAssertNil(state.turnID)
    }

    func testActivityAndSourcesRebuildFromArchivedConversation() {
        let state = ThreadViewState()
        let items: [JSONObject] = [
            ["type": "subAgentActivity", "id": "1", "agentThreadId": "child", "agentPath": "/root/design", "kind": "started"],
            ["type": "collabAgentToolCall", "id": "2", "receiverThreadIds": ["child"], "model": "local-model",
             "agentsStates": ["child": ["status": "completed", "message": "Reviewed."]]],
            ["type": "webSearch", "id": "3"],
            ["type": "mcpToolCall", "id": "4", "server": "Docs"],
        ]
        state.applyHistory(["turns": [["status": "completed", "items": items] as JSONObject]])
        XCTAssertEqual(state.activity.agents["child"]?.displayName, "design")
        XCTAssertEqual(state.activity.agents["child"]?.active, false)
        XCTAssertEqual(state.activity.agents["child"]?.summary, "Reviewed.")
        XCTAssertEqual(state.activity.sources, ["Web search", "Docs"])
    }
}
