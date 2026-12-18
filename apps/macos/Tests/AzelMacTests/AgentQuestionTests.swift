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
        XCTAssertEqual(store.pendingPrompt(for: thread)?.id, prompt.id)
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
        let window = window(card, size: size, acceptsKeys: true)
        defer { window.orderOut(nil) }
        XCTAssertTrue(form.selected(form.current.options[0].label))
        try click(try await renderedCenter("32,768", in: window), in: window)
        XCTAssertTrue(form.selected(form.current.options[1].label))
        try click(try await renderedCenter("Next", in: window, snapshot: "agent-question"), in: window)
        XCTAssertEqual(form.index, 1)
        try click(try await renderedCenter("Your answer", in: window), in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Recorded bound\nacross attempts", replacementRange: editor.selectedRange())
        let lastLine = try await renderedCenter("across attempts", in: window, snapshot: "agent-question-editing")
        let send = try center("Send answer", in: window)
        XCTAssertLessThan(lastLine.y - send.y, 46, "The action row should follow the growing field closely.")
        XCTAssertEqual(form.note, "Recorded bound\nacross attempts")
        try click(try await renderedCenter("Back", in: window, snapshot: "agent-question-free-text"), in: window)
        XCTAssertEqual(form.index, 0)
        XCTAssertTrue(form.selected(form.current.options[1].label))

        let light = self.window(card.environment(\.colorScheme, .light), size: size)
        defer { light.orderOut(nil) }
        try click(try await renderedCenter("Dismiss", in: light, snapshot: "agent-question-light"), in: light)
        XCTAssertNil(store.approval)
    }

    func testMaskedQuestionAnswerField() async throws {
        let store = DesktopStore()
        store.selected = DesktopSession(["id": "thread"], harness: .codex)
        let question: JSONObject = ["id": "private", "question": "Enter a test value", "isSecret": true]
        store.handleRequest(id: "request", method: "item/tool/requestUserInput",
                            params: ["threadId": "thread", "questions": [question]], from: .codex)
        let prompt = try XCTUnwrap(store.approval)
        let form = try XCTUnwrap(prompt.form)
        let window = window(ApprovalCard(prompt: prompt).environment(store).padding(12),
                            size: CGSize(width: 460, height: 220), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try click(try await renderedCenter("Your answer", in: window), in: window)
        let secure = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSSecureTextField }.first)
        let editor = try XCTUnwrap(secure.currentEditor() as? NSTextView)
        editor.insertText("sample", replacementRange: editor.selectedRange())
        try await settle(window)
        XCTAssertEqual(form.answers(for: form.current), ["sample"])
        XCTAssertTrue(try visibleText(in: window, snapshot: "agent-question-masked", matching: "sample").isEmpty)
    }
}

extension FilePreviewTests {
    func testCompactQuestionsKeepAnswerAndComposerReachable() async throws {
        let store = DesktopStore()
        store.started = true
        store.catalogFailures = Set(Harness.allCases)
        store.selected = DesktopSession(["id": "thread", "name": "Plot the results"], harness: .codex)
        let state = ThreadViewState()
        state.items = WorkspacePerformanceTests.transcript(turns: 2)
        state.turnID = "running"
        store.threadStates["codex/thread"] = state
        store.receive(["method": "item/completed", "params": ["threadId": "thread", "item": questionItem] as JSONObject], from: .codex)
        let form = try XCTUnwrap(store.approval?.form)
        store.notice = String(repeating: "A folder is unavailable. ", count: 10)
        store.queue = [try XCTUnwrap(QueuedMessage(["id": "later", "input": [["type": "text", "text": "Run more trials"]]]))]
        store.attachments = [try XCTUnwrap(ComposerAttachment(url: URL(fileURLWithPath: "/tmp/results.mp4")))]
        store.goal = ComposerGoal(["objective": "Review all plots", "status": "active"])
        store.mentions = [try XCTUnwrap(ComposerPlugin(["id": "test", "name": "Data", "installed": true, "enabled": true]))]
        store.draft = String(repeating: "Please check the plot.\n", count: 10)
        let prefs = DesktopPreferences(directory: try directory())
        prefs.reduceMotion = true
        let workspace = WorkspaceView().environment(store).environment(prefs).environment(DesktopNavigation())
        let window = window(workspace, size: CGSize(width: 720, height: 480), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let next = try await renderedCenter("Next", in: window, snapshot: "compact-question")
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.first)
        let draft = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertGreaterThanOrEqual(draft.convert(draft.bounds, to: nil).minY, 52)
        try click(next, in: window)
        XCTAssertEqual(form.index, 1)
        try click(try await renderedCenter("Your answer", in: window), in: window)
        let answer = try XCTUnwrap(window.firstResponder as? NSTextView)
        let text = "First line\nSecond line\nThird line\nFourth line"
        answer.insertText(text, replacementRange: answer.selectedRange())
        try await settle(window)
        XCTAssertTrue(window.firstResponder === answer)
        answer.insertText(" complete", replacementRange: answer.selectedRange())
        _ = try await renderedCenter("Send answer", in: window, snapshot: "compact-answer")
        XCTAssertEqual(form.note, text + " complete")
        XCTAssertFalse(try visibleText(in: window, matching: "complete").isEmpty)
        XCTAssertGreaterThanOrEqual(draft.convert(draft.bounds, to: nil).minY, 52)
    }
}

extension FilePreviewTests {
    func testInputMarksFollowPendingRequestsAcrossHarnesses() async throws {
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: try directory())
        let chats = try Harness.allCases.map { harness in
            try XCTUnwrap(DesktopSession(["id": "shared", "name": harness.title], harness: harness))
        }
        let rows = VStack(spacing: 0) {
            ForEach(chats) { chat in ChatRow(session: chat) }
        }.environment(store).environment(prefs).environment(DesktopNavigation())
        let window = window(rows, size: CGSize(width: 240, height: 100), backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window)

        func marks() async throws -> (blue: Int, orange: Int) {
            try await settle(window)
            let image = try bitmap(in: window)
            var blue = 0, orange = 0
            for y in 0..<image.pixelsHigh {
                for x in (image.pixelsWide - 50)..<image.pixelsWide {
                    guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.blueComponent - color.redComponent > 0.5 { blue += 1 }
                    if color.redComponent - color.blueComponent > 0.5 { orange += 1 }
                }
            }
            return (blue, orange)
        }

        for chat in chats {
            store.receive(["id": 1, "method": "item/tool/requestUserInput",
                           "params": ["threadId": "shared", "questions": [["id": "q", "question": "Which file?"]]] as JSONObject],
                          from: chat.harness)
            store.receive(["id": 2, "method": "item/permissions/requestApproval", "params": ["threadId": "child"]],
                          from: chat.harness)
            store.receive(["method": "thread/started", "params": ["thread": ["id": "child", "parentThreadId": "shared"]]],
                          from: chat.harness)
            XCTAssertNotNil(store.pendingPrompt(for: chat)?.form)
        }
        let questions = try await marks()
        XCTAssertGreaterThan(questions.blue, 100)
        XCTAssertEqual(questions.orange, 0)
        for chat in chats {
            store.receive(["method": "serverRequest/resolved", "params": ["requestId": 1]], from: chat.harness)
            XCTAssertEqual(store.pendingPrompt(for: chat)?.threadID, "child")
        }
        let approvals = try await marks()
        XCTAssertGreaterThan(approvals.orange, 100)
        XCTAssertEqual(approvals.blue, 0)
        for chat in chats {
            store.receive(["method": "thread/closed", "params": ["threadId": "child"]], from: chat.harness)
            XCTAssertNil(store.pendingPrompt(for: chat))
        }
        let cleared = try await marks()
        XCTAssertEqual(cleared.orange + cleared.blue, 0)
    }
}
