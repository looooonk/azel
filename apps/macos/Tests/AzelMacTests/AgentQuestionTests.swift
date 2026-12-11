import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor private let questionItem: JSONObject = [
    "id": "ask/1", "type": "agentMessage", "text": "Which token value?",
    "questions": [
        ["title": "The benchmark counts inputs and retries. Which token value should the two failure rows use in the plots and per-question data?",
         "options": ["Use each question’s recorded upper bound across all attempts, including interrupted calls.",
                     "Assign 32,768 tokens to each failed row (the learner’s per-request context limit).",
                     "Assign 2,048 tokens to each failed row (the report output limit)."]],
        ["title": "What label should the plot use?"]
    ] as [JSONObject]
]

@MainActor
final class AgentQuestionTests: XCTestCase {
    func testQuestionItemsOpenOnceAndKeepDraftsWhenSwitchingChats() throws {
        let store = DesktopStore()
        let thread = try XCTUnwrap(DesktopSession(["id": "thread"], harness: .codex))
        let state = ThreadViewState()
        store.threadStates[thread.id] = state
        store.selected = thread
        func notify(_ method: String, _ fields: JSONObject) {
            store.receive(["method": method, "params": fields.merging(["threadId": "thread"]) { $1 }], from: .codex)
        }
        notify("item/started", ["item": questionItem])
        notify("item/completed", ["item": questionItem])
        let prompt = try XCTUnwrap(store.approval)
        let form = try XCTUnwrap(prompt.form)
        XCTAssertEqual(store.approvals.count, 1)
        XCTAssertTrue(store.messages.isEmpty)
        form.select(form.current.options[1].label)
        form.index = 1
        form.note = "Upper bound"
        store.selected = DesktopSession(["id": "other"], harness: .codex)
        store.updateDisplay()
        XCTAssertNil(store.approval)
        store.selected = thread
        store.updateDisplay()
        XCTAssertTrue(store.approval?.form === form)
        let input = try form.reply(to: "ask/1")
        let expectedIDs = [#"["request_user_input_async","ask/1",0]"#, #"["request_user_input_async","ask/1",1]"#]
        for (index, block) in input.enumerated() {
            let lines = try XCTUnwrap(block["text"] as? String).components(separatedBy: "\n")
            let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [[String: String]])
            XCTAssertEqual(entries.first?["questionItemId"], expectedIDs[index])
            XCTAssertEqual(entries.first?["answer"], form.answers(for: form.questions[index]).first)
        }
        store.answer(prompt.id, choice: "decline")
        notify("turn/completed", ["turn": ["id": "t", "status": "completed", "items": [questionItem]] as JSONObject])
        XCTAssertNil(store.approval)
        XCTAssertEqual(store.messages.first?.text, "Which token value?")
        notify("item/completed", ["item": ["id": "plain", "type": "agentMessage", "text": "What now?\n- A\n- B"]])
        XCTAssertNil(store.approval)
    }

    func testClaudeMultiSelectAndFreeTextUseSeparateAnswers() throws {
        let store = DesktopStore()
        store.selected = DesktopSession(["id": "thread"], harness: .claude)
        let raw: JSONObject = ["id": "claude-multi:q0", "question": "Which checks?", "isOther": true,
                               "options": [["label": "Build", "description": "Compile the app"], ["label": "Test"]]]
        store.handleRequest(id: "request", method: "item/tool/requestUserInput",
                            params: ["threadId": "thread", "questions": [raw]], from: .claude)
        let form = try XCTUnwrap(store.approval?.form)
        XCTAssertEqual(form.current.options.first?.detail, "Compile the app")
        form.select("Test")
        form.select("Build")
        form.note = "Package"
        XCTAssertEqual(form.answers(for: form.current), ["Build", "Test", "Package"])
        form.select("Build")
        XCTAssertEqual(form.answers(for: form.current), ["Test", "Package"])
    }
}

extension FilePreviewTests {
    func testRenderedQuestionChoices() async throws {
        let store = DesktopStore()
        store.selected = DesktopSession(["id": "thread"], harness: .codex)
        let state = ThreadViewState()
        store.threadStates["codex/thread"] = state
        store.receive(["method": "item/completed", "params": ["threadId": "thread", "item": questionItem] as JSONObject], from: .codex)
        let prompt = try XCTUnwrap(store.approval)
        let form = try XCTUnwrap(prompt.form)
        let size = CGSize(width: 560, height: 340)
        let card = ApprovalCard(prompt: prompt).environment(store).padding(12)
        let window = window(card, size: size)
        defer { window.orderOut(nil) }
        XCTAssertTrue(form.selected(form.current.options[0].label))
        try click(try await renderedCenter("32,768", in: window), in: window)
        XCTAssertTrue(form.selected(form.current.options[1].label))
        try click(try await renderedCenter("Next", in: window, snapshot: "agent-question"), in: window)
        XCTAssertEqual(form.index, 1)
        try click(try await renderedCenter("Back", in: window, snapshot: "agent-question-free-text"), in: window)
        XCTAssertEqual(form.index, 0)
        XCTAssertTrue(form.selected(form.current.options[1].label))

        let light = self.window(card.environment(\.colorScheme, .light), size: size)
        defer { light.orderOut(nil) }
        try click(try await renderedCenter("Dismiss", in: light, snapshot: "agent-question-light"), in: light)
        XCTAssertNil(store.approval)
    }
}
