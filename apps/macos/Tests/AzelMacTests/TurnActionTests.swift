import XCTest
@testable import AzelMac

@MainActor
final class TurnActionTests: XCTestCase {
    func testEditTargetsOnlyTheOriginalPromptAndPreservesMixedInput() async throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        store.selected = session
        let state = ThreadViewState()
        store.threadStates[session.id] = state
        let mention: JSONObject = ["type": "mention", "name": "Test", "path": "plugin://test"]
        let prompt: JSONObject = ["type": "userMessage", "id": "request", "content": DesktopStore.turnInput("Original", attachments: [mention])]
        let steer: JSONObject = ["type": "userMessage", "id": "steer", "content": DesktopStore.turnInput("Also", attachments: [])]
        state.applyHistory(["turns": [
            ["id": "t1", "status": "completed", "items": []],
            ["id": "t2", "status": "interrupted", "items": [prompt, steer]]
        ] as [JSONObject]])
        store.updateDisplay()
        let requests = store.messages.filter { $0.role == .user }
        let edit = try XCTUnwrap(store.editTarget(requests[0]))
        XCTAssertEqual(edit.text, "Original")
        XCTAssertEqual(edit.attachments.first?["path"] as? String, "plugin://test")
        XCTAssertEqual(edit.turn, "t2")
        XCTAssertEqual(edit.previous, "t1")
        XCTAssertNil(store.editTarget(requests[1]))
        state.turnID = "t3"
        store.updateDisplay()
        XCTAssertNil(store.editTarget(requests[0]))
        state.turnID = nil
        state.items += ChatMessage.turnEnding(["id": "new", "status": "completed"])
        store.updateDisplay()
        do {
            store.editingPrompt = edit
            edit.text = "Stale"
            try await store.retry(edit)
            XCTFail("A stale editor must not clear a newer turn")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
    }

    func testLiveCodex() async throws { try await exercise(.codex, model: "gpt-6-luna") }
    func testLiveClaude() async throws { try await exercise(.claude, model: "claude-haiku-5-5") }
    func testLiveAntigravity() async throws { try await exercise(.antigravity, model: "gemini-4-hydrogen") }

    func testInterruptedCodex() async throws { try await exercise(.codex, model: "gpt-6-luna", interrupt: true) }
    func testInterruptedClaude() async throws { try await exercise(.claude, model: "claude-haiku-5-5", interrupt: true) }
    func testInterruptedAntigravity() async throws { try await exercise(.antigravity, model: "gemini-4-hydrogen", interrupt: true) }

    private func exercise(_ harness: Harness, model: String, interrupt: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_TURNS"] == "1" else { throw XCTSkip("Opt-in live turns") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        store.chatDefaults.automaticTitles = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-turns-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let choice = try XCTUnwrap(store.models.first { $0.id == model || (harness == .claude && $0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(choice.id)
        store.effort = "medium"
        func settle() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while store.busy || store.sending || store.loading {
                guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Timed out") }
                try await Task.sleep(for: .milliseconds(100))
            }
            if let error = store.notice { throw DesktopError(error) }
        }
        func prompts() -> [String] { store.messages.filter { $0.role == .user }.map(\.text) }
        if interrupt {
            store.permission = "Full Access"
            store.draft = "Run the shell command `sleep 20` in this folder, then reply with just OK."
            store.send()
            let limit = ContinuousClock.now.advanced(by: .seconds(60))
            while store.busy && !store.messages.contains(where: { $0.role == .tool && $0.progress == .running }) {
                guard ContinuousClock.now < limit else { throw DesktopError("Command did not start") }
                try await Task.sleep(for: .milliseconds(100))
            }
            let source = try XCTUnwrap(store.selected)
            let request = try XCTUnwrap(store.messages.first { $0.role == .user })
            XCTAssertNil(store.editTarget(request))
            store.stop()
            try await settle()
            XCTAssertTrue(store.messages.last?.text.hasPrefix("Interrupted") == true)
            let edit = try XCTUnwrap(store.editTarget(request))
            let new = "Reply only quartz. No tools."
            store.editingPrompt = edit
            edit.text = new
            try await store.retry(edit)
            try await settle()
            XCTAssertEqual(prompts(), [new])
            XCTAssertTrue(store.messages.last { $0.role == .assistant }?.text.localizedCaseInsensitiveContains("quartz") == true)
            let retried = try XCTUnwrap(store.selected)
            store.newChat()
            for id in Set([source.threadID, retried.threadID]) {
                _ = try await peer.request("thread/archive", ["threadId": id])
            }
            return
        }
        let first = "The code word is amber. Reply only OK. No tools."
        let second = "Change the code word to teal. Reply only OK. No tools."
        let query = "What is the **current** code word? Reply with just that word. No tools."
        let third = "The code word now changes to silver. Reply only OK. No tools."
        for prompt in [first, second, third] {
            store.draft = prompt
            store.send()
            try await settle()
        }
        let source = try XCTUnwrap(store.selected)
        let cutoff = try XCTUnwrap(store.messages.compactMap(\.finishedTurnID).first)
        store.draft = "unsent"
        try await store.fork(after: cutoff)
        let copy = try XCTUnwrap(store.selected)
        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(prompts(), [first])
        XCTAssertEqual(store.model, choice.id)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft = query
        store.send()
        try await settle()
        XCTAssertTrue(store.messages.last { $0.role == .assistant }?.text.localizedCaseInsensitiveContains("amber") == true)
        store.open(source)
        try await settle()
        XCTAssertEqual(prompts(), [first, second, third])
        XCTAssertEqual(store.draft, "unsent")
        let message = try XCTUnwrap(store.messages.first { $0.role == .user && $0.text == second })
        let edit = try XCTUnwrap(store.editTarget(message))
        XCTAssertEqual(edit.inPlace, harness == .codex)
        store.editingPrompt = edit
        edit.text = query
        try await store.retry(edit)
        try await settle()
        let retried = try XCTUnwrap(store.selected)
        XCTAssertNil(store.editingPrompt)
        XCTAssertEqual(retried.id == source.id, edit.inPlace)
        if edit.inPlace {
            XCTAssertEqual(store.draft, "unsent")
        } else {
            XCTAssertNil(store.threadStates[source.id]?.editingPrompt)
            XCTAssertEqual(store.threadStates[source.id]?.draft, "unsent")
        }
        XCTAssertEqual(prompts(), [first, query])
        XCTAssertTrue(store.messages.last { $0.role == .assistant }?.text.localizedCaseInsensitiveContains("amber") == true)
        store.newChat()
        store.open(retried)
        try await settle()
        XCTAssertEqual(prompts(), [first, query])
        store.newChat()
        for id in Set([source.threadID, copy.threadID, retried.threadID]) {
            _ = try await peer.request("thread/archive", ["threadId": id])
        }
    }
}
