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
