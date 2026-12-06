import XCTest
@testable import AzelMac

final class TranscriptPresentationTests: XCTestCase {
    @MainActor func testQuestionRepliesAndBrowserCompletionsInHistoryAndLiveDeltas() throws {
        let envelope = #"""
        <send_user_message_question_reply>
        [{"questionItemId":"private-id","question":"Which file?","answer":"Use the original."}]
        </send_user_message_question_reply>
        """#
        let user: JSONObject = ["id": "u", "type": "userMessage", "content": [["type": "text", "text": envelope]]]
        let directive = #"::browser-complete{title="Checked file"}"#
        let event: JSONObject = ["id": "activity", "type": "agentMessage", "text": directive]
        let final: JSONObject = ["id": "reply", "type": "agentMessage", "text": directive + "\n\nDone."]
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "thread"], harness: .codex))
        store.selected = session
        let state = ThreadViewState()
        store.threadStates[session.id] = state
        state.applyHistory(["turns": [["items": [user, event, final]]]])
        store.updateDisplay()
        XCTAssertEqual(store.messages.map(\.text), ["> Which file?\n\nUse the original.", "Done."])
        state.items = []
        func send(_ method: String, _ fields: JSONObject) {
            store.receive(["method": method, "params": fields.merging(["threadId": "thread"]) { $1 }], from: .codex)
        }
        send("turn/started", ["turn": ["id": "turn"]])
        for part in ["::brow", "ser-complete{title=", "\"Checked file\"", "}"] {
            send("item/agentMessage/delta", ["itemId": "stream", "delta": part])
            store.updateDisplay()
            XCTAssertTrue(store.messages.isEmpty)
        }
        send("item/agentMessage/delta", ["itemId": "stream", "delta": "\n\nDone."])
        store.updateDisplay()
        XCTAssertEqual(store.messages.map(\.text), ["Done."])
        let example = "```text\n" + directive + "\n```"
        XCTAssertEqual(TranscriptPresentation.assistantText(example, streaming: false), example)
        XCTAssertEqual(TranscriptPresentation.userText("Example:\n" + envelope), "Example:\n" + envelope)
    }
}
