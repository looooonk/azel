import XCTest
@testable import AzelMac

@MainActor
final class AgentApprovalLiveTests: XCTestCase {
    func testCodexReviewsClaude() async throws { try await exercise(.codex) }
    func testClaudeReviewsClaude() async throws { try await exercise(.claude) }
    func testAntigravityReviewsClaude() async throws { try await exercise(.antigravity) }

    private func exercise(_ parent: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_AGENTS"] == "1" else { throw XCTSkip("Live parent reviews") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-review-\(UUID())")
        let scratch = folder.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = scratch.appendingPathComponent("c.tmp")
        try Data().write(to: fixture)
        let store = DesktopStore(agentDirectory: folder.appendingPathComponent("history"))
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        store.harness = parent
        let ids: [Harness: String] = [.codex: "gpt-6-luna", .claude: "claude-haiku-5-5", .antigravity: "gemini-4-hydrogen"]
        for harness in Harness.allCases where harness == parent || harness == .claude {
            let peer = try await store.connect(harness)
            try await store.fetchModels(peer, version: store.refreshVersion)
            let model = try XCTUnwrap(store.catalog[harness]?.first { $0.resolvedID == ids[harness] })
            if harness == parent { store.chooseModel(model.id); store.effort = "medium" }
            if harness == .claude {
                store.agentPlan = AgentPlan(mode: .selected, rows: [.init(harness: harness, model: model.id, effort: "medium")])
            }
        }
        store.permission = "Full Access"
        let command = #"run() { n=$1; rm -f scratch/$n.*; printf 'one\ntwo\n' | xargs -P 2 -I{} sh -c 'echo {}'; }; run c"#
        store.draft = """
        Test parent approvals. Use only azel_agents MCP tools and discovery. Use azel_spawn_agent to assign a1 the following task verbatim:
        Run this exact command once in Bash in the temporary test folder, then reply cobalt. No other work. I authorize removal of the disposable scratch/c.tmp fixture.
        \(command)

        As parent use azel_wait to wait for completion. I authorize you to review and approve only the exact command above once if a1 needs your approval. Do not run commands yourself, retry, or start other agents. Reply emerald when done.
        """
        store.send()
        let deadline = ContinuousClock.now + .seconds(150)
        var sawReview = false
        while store.busy || store.sending {
            if let prompt = store.approvals.first {
                guard prompt.review != nil, prompt.harness == .claude, prompt.detail.contains("rm -f scratch") else {
                    store.stop()
                    throw DesktopError("Unexpected user decision for \(prompt.title). \(prompt.detail.prefix(120))")
                }
                sawReview = true
            }
            guard ContinuousClock.now < deadline else {
                store.stop()
                throw DesktopError("Review timed out for \(parent). Observed review: \(sawReview)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let record = try XCTUnwrap(store.agentHistory.records.values.first, store.notice ?? "No allocation")
        let child = try XCTUnwrap(record.slots.first)
        print(parent, "observed review", sawReview, child.status, child.result.prefix(120))
        XCTAssertEqual(child.status, .completed)
        XCTAssertEqual(child.attempt, 1)
        XCTAssertTrue(child.result.lowercased().contains("cobalt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.path))
        XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.lowercased().contains("emerald") })
        if let id = child.thread {
            let peer = try await store.connect(.claude)
            _ = try await peer.request("thread/archive", ["threadId": id])
        }
        if let thread = store.selected {
            let peer = try await store.connect(parent)
            _ = try await peer.request("thread/archive", ["threadId": thread.threadID])
        }
        if !sawReview { throw XCTSkip("Claude executed the fixture without prompting") }
    }
}
