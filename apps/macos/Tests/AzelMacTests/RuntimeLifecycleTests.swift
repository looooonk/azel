import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class RuntimeLifecycleTests: XCTestCase {
    func testItemsAndErrorsFromOldTurnsCannotModifyTheCurrentReply() throws {
        for source in Harness.allCases {
            let store = DesktopStore()
            let session = try XCTUnwrap(DesktopSession(["id": "thread"], harness: source))
            let state = ThreadViewState()
            store.sessionIndex[session.id] = session
            store.threadStates[session.id] = state
            store.selected = session
            func emit(_ method: String, _ fields: JSONObject, turn: String? = nil) {
                var params = fields
                params["threadId"] = session.threadID
                params["turnId"] = turn
                store.receive(["method": method, "params": params], from: source)
            }
            emit("turn/started", ["turn": ["id": "first"]])
            emit("turn/completed", ["turn": ["id": "first", "status": "completed"]])
            emit("turn/started", ["turn": ["id": "next"]])
            emit("item/started", ["item": ["id": "answer", "type": "agentMessage", "text": "Ready"]], turn: "next")
            let stale: JSONObject = ["id": "answer", "type": "agentMessage", "text": "Late [link](source.md)",
                                      "questions": [["question": "This question has expired."]]]
            emit("item/completed", ["item": stale], turn: "first")
            emit("item/started", ["item": ["id": "other", "type": "agentMessage", "text": "Another"]], turn: "first")
            emit("thread/tokenUsage/updated", ["tokenUsage": ["total": ["outputTokens": 9000]]], turn: "first")
            emit("error", ["error": ["message": "Unrelated error"]], turn: "first")
            emit("item/agentMessage/delta", ["itemId": "answer", "delta": "!"])
            emit("turn/completed", ["turn": ["id": "next", "status": "completed"]])
            let completed = state.items
            XCTAssertEqual(completed.map(\.role), [.separator, .assistant, .separator])
            XCTAssertEqual(completed.first { $0.role == .assistant }?.text, "Ready!")
            XCTAssertTrue(state.activity.sources.providers.isEmpty)
            XCTAssertTrue(store.approvals.isEmpty)
            XCTAssertNil(state.lastTotalOutput)
            store.selected = nil
            emit("turn/completed", ["turn": ["id": "next", "status": "completed", "items": [stale]] as JSONObject])
            emit("item/agentMessage/delta", ["itemId": "answer", "delta": "late"], turn: "next")
            emit("item/completed", ["item": stale], turn: "next")
            XCTAssertEqual(state.items, completed)
            XCTAssertTrue(store.unread.isEmpty)
            XCTAssertFalse(store.sessionIndex[session.id]?.active == true)
        }
    }

    func testRepeatedCodexStartDoesNotResurrectStoppedTurnOrRestartItsClock() throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "current"], harness: .codex))
        let state = ThreadViewState()
        store.sessionIndex[session.id] = session
        store.threadStates[session.id] = state
        store.selected = session
        func emit(_ method: String, _ id: String, _ start: Double) {
            let turn: JSONObject = ["id": id, "startedAt": start, "status": "completed"]
            store.receive(["method": method, "params": ["threadId": "current", "turn": turn] as JSONObject], from: .codex)
        }
        emit("turn/started", "first", 10)
        emit("turn/started", "first", 20)
        XCTAssertEqual(state.liveTurnStarted, Date(timeIntervalSince1970: 10))
        emit("turn/completed", "first", 10)
        emit("turn/started", "first", 30)
        XCTAssertFalse(store.busy)
        XCTAssertFalse(store.selected?.active == true)
        emit("turn/started", "second", 40)
        emit("turn/started", "first", 10)
        XCTAssertEqual(state.turnID, "second")
        XCTAssertEqual(state.liveTurnStarted, Date(timeIntervalSince1970: 40))
    }
}

extension RuntimeLifecycleTests {
    func testClosedThreadStopsBeingActiveAndClearsItsServerRequests() throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "current"], harness: .codex))
        let state = ThreadViewState()
        store.sessionIndex[session.id] = session
        store.threadStates[session.id] = state
        store.selected = session
        let params: JSONObject = ["threadId": session.threadID, "turn": ["id": "t"]]
        store.receive(["method": "turn/started", "params": params], from: .codex)
        store.handleRequest(id: "question", method: "item/commandExecution/requestApproval", params: params, from: .codex)
        XCTAssertTrue(store.busy)
        XCTAssertFalse(store.canArchive(session.id))
        XCTAssertNotNil(store.approval)
        store.receive(["method": "thread/closed", "params": params], from: .codex)
        XCTAssertFalse(store.busy)
        XCTAssertTrue(store.canArchive(session.id))
        XCTAssertNil(store.approval)
        XCTAssertEqual(store.selected?.active, false)
        XCTAssertNil(state.liveTurnStarted)
    }

    func testDisconnectKeepsCurrentTranscriptAndDraftButDropsIdleBackgroundData() async throws {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if request["method"] == "disconnect":
                break
            if "id" in request:
                print(json.dumps({"id":request["id"],"result":{}}), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        let peer = try await store.connect(.codex)
        let open = try XCTUnwrap(DesktopSession(["id": "open"], harness: .codex))
        let background = try XCTUnwrap(DesktopSession(["id": "background"], harness: .codex))
        let unrelated = try XCTUnwrap(DesktopSession(["id": "other"], harness: .claude))
        let external = try XCTUnwrap(DesktopSession(["id": "external", "status": ["type": "active"]], harness: .codex))
        store.sessionIndex[external.id] = external
        store.threadStates[external.id] = ThreadViewState()
        store.selected = open
        for session in [open, background, unrelated] {
            let state = ThreadViewState()
            state.resumed = true
            state.draft = "draft"
            state.items = [ChatMessage(id: "item", role: .assistant, text: "Reply", title: "")]
            store.sessionIndex[session.id] = session
            store.threadStates[session.id] = state
            let params: JSONObject = ["threadId": session.threadID, "turn": ["id": "t"]]
            store.receive(["method": "turn/started", "params": params], from: session.harness)
        }
        do { _ = try await peer.request("disconnect"); XCTFail("Expected disconnect") } catch {}
        XCTAssertNil(store.peers[.codex])
        XCTAssertEqual(store.selected?.active, false)
        XCTAssertTrue(store.canArchive(open.id))
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.messages.first?.text, "Reply")
        XCTAssertEqual(store.threadStates[background.id]?.draft, "draft")
        XCTAssertEqual(store.threadStates[background.id]?.items.count, 0)
        XCTAssertTrue(store.canArchive(background.id))
        XCTAssertEqual(store.threadStates[unrelated.id]?.turnID, "t")
        XCTAssertEqual(store.sessionIndex[unrelated.id]?.active, true)
        XCTAssertEqual(store.sessionIndex[external.id]?.active, true)
    }

    func testFailedReleaseDropsHistoryUnlessTheRuntimeRetainsOwnership() async throws {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            reply = {"id":request["id"],"result":{}}
            if request["method"] == "thread/release":
                if request["params"]["threadId"] == "retained":
                    reply["result"] = {"released":False}
                else:
                    reply = {"id":request["id"],"error":{"code":-32000,"message":"Unavailable"}}
            print(json.dumps(reply), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        _ = try await store.connect(.claude)
        for id in ["unavailable", "retained"] {
            let thread = try XCTUnwrap(DesktopSession(["id": id], harness: .claude))
            let state = ThreadViewState()
            state.items = [ChatMessage(id: "reply", role: .assistant, text: "Long reply", title: "")]
            state.resumed = true
            state.draft = "Unsent"
            store.threadStates[thread.id] = state
            store.releaseIfIdle(thread)
            await state.release?.value
            XCTAssertEqual(state.items.isEmpty, id == "unavailable")
            XCTAssertEqual(state.resumed, id == "retained")
            XCTAssertEqual(state.draft, "Unsent")
        }
    }
}
