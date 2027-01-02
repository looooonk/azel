import XCTest
@testable import AzelMac

@MainActor
final class AgentRecoveryLiveTests: XCTestCase {
    func testRecoverCodex() async throws { try await recover(.codex, model: "gpt-6-luna") }
    func testRecoverClaude() async throws { try await recover(.claude, model: "claude-haiku-5-5") }
    func testRecoverAntigravity() async throws { try await recover(.antigravity, model: "gemini-4-hydrogen") }

    /// Drive the parent tools directly so the interruption lands during a known wait.
    private func recover(_ harness: Harness, model: String) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_AGENTS"] == "1" else { throw XCTSkip("Live recovery") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DesktopStore(agentDirectory: folder.appendingPathComponent("history"))
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let choice = try XCTUnwrap(store.catalog[harness]?.first { $0.resolvedID == model })
        let plan = AgentPlan(mode: .selected, rows: [.init(harness: harness, model: choice.id, effort: "medium")])
        let parent = ComposerChoices(harness: .codex, permission: "Full Access", model: "gpt-6-luna",
                                     effort: "medium", fastTier: nil)
        let run = try AgentRun(store: store, plan: plan, choices: parent, directory: folder.path, roots: [folder.path], original: "")
        defer { run.cancel() }
        _ = try await run.prepare(existing: nil)

        func waitUntil(_ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(120)
            while !done() {
                let slot = run.record.slots[0]
                guard slot.status.active, !run.closed, ContinuousClock.now < deadline else {
                    throw DesktopError("Unexpected \(slot.status) during recovery. \(slot.result.prefix(180))")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        let task = "Call azel_wait with timeout_ms 20000 once to wait for the parent. Do nothing else. No commands or files."
        _ = try await run.perform("azel_spawn_agent", sender: "parent", args: ["slot": "a1", "task": task])
        try await waitUntil { run.waiting["a1"] != nil }
        let original = try XCTUnwrap(run.record.slots[0].thread)
        _ = try await run.perform("azel_interrupt_agent", sender: "parent", args: ["slot": "a1"])
        XCTAssertEqual(run.record.slots[0].status, .interrupted)

        for fresh in [false, true] {
            let word = fresh ? "sapphire" : "amber"
            let args: JSONObject = ["slot": "a1", "fresh": fresh, "task": "Reply only \(word). No tools or other work."]
            _ = try await run.perform("azel_followup", sender: "parent", args: args)
            try await waitUntil { run.record.slots[0].status == .completed }
            let slot = run.record.slots[0]
            XCTAssertEqual(slot.thread != original, fresh)
            XCTAssertTrue(slot.result.lowercased().contains(word), slot.result)
        }

        if harness == .claude {
            // Under Full Access, Claude may still ask about a compound
            // command it cannot check. Only disposable test files are in scope.
            let scratch = folder.appendingPathComponent("scratch")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data().write(to: scratch.appendingPathComponent("c.tmp"))
            let command = #"run() { n=$1; rm -f scratch/$n.*; printf 'one\ntwo\n' | xargs -P 2 -I{} sh -c 'echo {}'; }; run c"#
            let prompt = "Run this exact Bash command once in the temporary test folder. No other work or tools. The file is a disposable test fixture.\n\(command)"
            _ = try await run.perform("azel_followup", sender: "parent", args: ["slot": "a1", "task": prompt])
            try await waitUntil { !store.approvals.isEmpty || run.record.slots[0].status == .completed }
            if let approval = store.approvals.first {
                print("Claude requested a Full Access decision. Reason displayed: \(approval.detail.contains("could not be checked"))")
                XCTAssertTrue(approval.detail.contains("rm -f scratch"))
                XCTAssertEqual(run.summary(run.record.slots[0])["waitingFor"] as? String, "parentApproval")
                XCTAssertNotNil(run.alerts["a1"])
                let attempt = run.record.slots[0].attempt
                let review = try await run.perform("azel_review_request", sender: "parent", args: ["slot": "a1"])
                let tool = try XCTUnwrap(review["tool"] as? JSONObject)
                let input = try XCTUnwrap(tool["input"] as? JSONObject)
                guard tool["name"] as? String == "Bash", input["command"] as? String == command else {
                    throw DesktopError("Unexpected tool invocation")
                }
                let id = try XCTUnwrap(review["request_id"] as? String)
                _ = try await run.perform("azel_answer_request", sender: "parent",
                                          args: ["slot": "a1", "request_id": id, "decision": "approve"])
                XCTAssertTrue(store.approvals.isEmpty)
                try await waitUntil { run.record.slots[0].status == .completed }
                XCTAssertEqual(run.record.slots[0].attempt, attempt)
                XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("c.tmp").path))
            }
        }

        let replacement = try XCTUnwrap(run.record.slots[0].thread)
        XCTAssertEqual(run.record.slots[0].previousThreads, [original])
        run.close()
        for thread in [original, replacement] {
            _ = try await peer.request("thread/archive", ["threadId": thread])
        }
    }
}
