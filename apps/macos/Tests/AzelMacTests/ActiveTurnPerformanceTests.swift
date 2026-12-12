import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class ActiveTurnPerformanceTests: XCTestCase {
    func testStreamingInLongRunningTurn() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for groups in [1, 200] {
            let store = DesktopStore()
            let chat = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
            store.selected = chat
            let state = ThreadViewState()
            store.threadStates[chat.id] = state
            state.turnID = "turn"
            state.items = WorkspacePerformanceTests.transcript(turns: groups).filter {
                $0.role != .separator && ($0.role != .user || $0.id == "u0")
            }
            state.items.append(ChatMessage(id: "reply", role: .assistant, text: "Hello", title: "Azel"))
            store.updateDisplay()
            let start = ContinuousClock.now
            for index in 0..<300 {
                let params: JSONObject = ["threadId": chat.threadID, "itemId": "reply", "turnId": "turn",
                                          "delta": index.isMultiple(of: 25) ? "\n\nNext paragraph" : " word\(index)"]
                store.receive(["method": "item/agentMessage/delta", "params": params], from: chat.harness)
                store.updateDisplay()
            }
            let deltas = ContinuousClock.now
            for index in 0..<150 {
                var tool = ChatMessage(id: "next-\(index)", role: .tool, text: "", title: "Checking", toolKind: .command)
                state.put(tool)
                store.updateDisplay()
                tool.toolStatus = "completed"
                tool.text = "OK"
                state.put(tool)
                store.updateDisplay()
            }
            let tools = ContinuousClock.now
            print("PERF active \(groups) groups, 300 deltas \(deltas - start), 150 tools \(tools - deltas)")
            XCTAssertEqual(store.turns, TranscriptTurn.partition(state.items, splittingAtRequests: true))
            XCTAssertTrue(state.items[state.items.count - 151].text.hasSuffix(" word299"))
        }
    }

    func testReceivingManyToolCalls() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let state = ThreadViewState()
        state.items = WorkspacePerformanceTests.transcript(turns: 600)
        let before = state.items.count
        let start = ContinuousClock.now
        for index in 0..<1_000 {
            var tool = ChatMessage(id: "tool-\(index)", role: .tool, text: "", title: "Checking", toolKind: .command)
            state.put(tool)
            tool.toolStatus = "completed"
            tool.text = "OK"
            state.put(tool)
        }
        print("PERF 1000 tool starts and completions \(ContinuousClock.now - start)")
        XCTAssertEqual(state.items.count, before + 1_000)
    }
}
