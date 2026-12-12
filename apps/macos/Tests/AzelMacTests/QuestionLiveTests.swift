import XCTest
@testable import AzelMac

@MainActor
final class QuestionLiveTests: XCTestCase {
    func testCodexAsyncQuestion() async throws {
        try await roundTrip(.codex, tool: "request_user_input_async")
    }

    func testCodexAsyncQuestionAfterTurn() async throws {
        try await roundTrip(.codex, tool: "request_user_input_async", afterTurn: true)
    }

    func testCodexPlanQuestion() async throws {
        try await roundTrip(.codex, tool: "request_user_input")
    }

    func testClaudeQuestion() async throws {
        try await roundTrip(.claude, tool: "AskUserQuestion")
    }

    private func roundTrip(_ harness: Harness, tool: String, afterTurn: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-question-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DesktopStore(chatSettings: ChatSettingsStore(file: folder.appendingPathComponent("settings.json")), turnSpeedHistory: TurnSpeedHistory(directory: folder))
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : $0.id == "claude-haiku-5-5" || $0.name.contains("Haiku 5.5") })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.planMode = tool == "request_user_input"
        let question = "Ask which ink color I prefer, with Azure and Copper as the two choices. Once I give my answer, repeat the color I chose."
        if store.planMode {
            // The blocking question tool can be deferred, so allow discovery.
            store.draft = """
            This is a Plan mode test of the blocking message_user.request_user_input tool.
            Use tool_search to find the exact tool if needed. Call message_user.request_user_input,
            which waits for an answer. Do not call request_user_input_async. \(question)
            """
        } else {
            store.draft = "Use the \(tool) tool now. \(question) Use no other tools."
        }
        if afterTurn { store.draft += " Finish this turn with the word Waiting immediately after calling the tool." }
        store.send()
        let deadline = ContinuousClock.now + .seconds(120)
        func tick() async throws {
            if let notice = store.notice { throw DesktopError(notice) }
            guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Timed out waiting for \(tool)") }
            try await Task.sleep(for: .milliseconds(75))
        }
        while store.approval == nil && store.busy { try await tick() }
        let prompt = try XCTUnwrap(store.approval, "The harness did not send \(tool).")
        let form = try XCTUnwrap(prompt.form)
        if tool == "request_user_input_async" {
            guard case .assistant = prompt.source else { return XCTFail("Expected a nonblocking question item") }
        } else if case .assistant = prompt.source {
            // Finish answering and archive the temporary chat even if the
            // model picked the other question tool.
            XCTFail("Expected a blocking request")
        }
        if afterTurn {
            while store.busy { try await tick() }
        }
        form.select(try XCTUnwrap(form.current.options.first { $0.label.localizedCaseInsensitiveContains("copper") }).label)
        store.draft = "An unsent draft"
        store.answer(prompt.id, choice: "submit")
        while store.approval != nil || store.busy || store.submitting { try await tick() }
        let reply = try XCTUnwrap(store.messages.last { $0.role == .assistant })
        if case let .assistant(itemID) = prompt.source { XCTAssertNotEqual(reply.id, itemID) }
        XCTAssertTrue(reply.text.localizedCaseInsensitiveContains("copper"), reply.text)
        XCTAssertEqual(store.draft, "An unsent draft")
        let session = try XCTUnwrap(store.selected)
        if harness.bridged { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
    }
}
