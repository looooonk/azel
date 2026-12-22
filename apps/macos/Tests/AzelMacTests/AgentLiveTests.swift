import XCTest
@testable import AzelMac

@MainActor
final class AgentLiveTests: XCTestCase {
    func testCodexParent() async throws { try await exercise(.codex) }
    func testClaudeParent() async throws { try await exercise(.claude) }
    func testAntigravityParent() async throws { try await exercise(.antigravity) }

    func testResumeCodex() async throws { try await exercise(.codex, resume: true) }
    func testResumeClaude() async throws { try await exercise(.claude, resume: true) }
    func testResumeAntigravity() async throws { try await exercise(.antigravity, resume: true) }

    private func exercise(_ parent: Harness, resume: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_AGENTS"] == "1" else { throw XCTSkip("Live cross-harness agents") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-agent-test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DesktopStore(agentDirectory: folder.appendingPathComponent("history"))
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        store.harness = parent
        let ids: [Harness:String] = [.codex:"gpt-6-luna", .claude:"claude-haiku-5-5", .antigravity:"gemini-4-hydrogen"]
        store.agentPlan.mode = .selected
        for harness in Harness.allCases {
            let peer = try await store.connect(harness)
            try await store.fetchModels(peer, version: store.refreshVersion)
            let model = try XCTUnwrap(store.catalog[harness]?.first { $0.resolvedID == ids[harness] },
                                      "\(harness) models: \(store.catalog[harness]?.map(\.resolvedID) ?? [])")
            if harness == parent { store.chooseModel(model.id); store.effort = "medium" }
            store.agentPlan.rows.append(.init(harness: harness, model: model.id, effort: "medium"))
        }
        store.permission = "Ask for approval"
        let child: Harness = parent == .codex ? .antigravity : parent == .claude ? .codex : .claude
        if resume {
            store.agentPlan = AgentPlan()
            store.draft = "Reply only with the word sky. No tools."
            store.send()
            let end = ContinuousClock.now + .seconds(120)
            while store.busy || store.sending {
                guard ContinuousClock.now < end else { throw DesktopError("First turn timed out") }
                try await Task.sleep(for: .milliseconds(150))
            }
            XCTAssertNotNil(store.selected)
            store.agentPlan.mode = .selected
            let model = try XCTUnwrap(store.catalog[child]?.first { $0.resolvedID == ids[child] })
            store.agentPlan.rows = [.init(harness: child, model: model.id, effort: "medium")]
        }
        store.draft = resume ? """
        Test the selected Azel slot a1. Use only azel_agents MCP tools and tool discovery. No commands or files.
        Use azel_spawn_agent to give a1 this exact task: "Send parent the message amber via azel_send_message. Use azel_wait for the reply. Then answer cobalt."
        On amber send a1 the message violet using azel_send_message. Wait for completion. Call azel_followup once on a1 with task "Answer only indigo".
        Wait for completion again and reply only emerald. No other work.
        """ : """
        Test the three user-selected Azel agents. Use ONLY azel_agents MCP tools (tool discovery is fine).
        Spawn all 3 in parallel. Give each the exact task: "Use azel_send_message to send parent the word amber, then reply with just cobalt. No other work."
        Wait for all results with azel_wait. Reply with the word emerald if all succeed. No files, commands, native agents or other work.
        """
        store.send()
        let deadline = ContinuousClock.now + .seconds(240)
        var prior = ""
        var queued = false
        while store.busy || store.sending {
            if resume, !queued, !store.sending, !store.agentRuns.isEmpty {
                queued = true
                store.draft = "Reply only with the word quartz. No tools."
                store.deliver(.afterTurn)
            }
            if let approval = store.approval {
                guard approval.harness == .antigravity, approval.detail.contains("MCP Tool azel_") else {
                    store.stop()
                    throw DesktopError("Unexpected prompt: \(approval.detail.prefix(160))")
                }
                store.answer(approval.id, choice: "accept")
            }
            let state = store.activity.agents.values.map { "\($0.agentHarness?.rawValue ?? "") \($0.status)" }.sorted().joined(separator: ", ")
            if state != prior { print(parent, state); prior = state }
            if ContinuousClock.now > deadline {
                store.stop()
                throw DesktopError("Timed out. \(state) \(store.notice ?? "")")
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        let record = try XCTUnwrap(store.agentHistory.records.values.first, store.notice ?? "No allocation")
        print(parent, record.slots.map { ($0.name, $0.status, $0.result.prefix(160)) }, record.mail.map { ($0.from, $0.kind, $0.text.prefix(60)) })
        XCTAssertEqual(record.slots.map(\.status), resume ? [.completed] : [.completed, .completed, .completed])
        if resume {
            XCTAssertTrue(record.mail.contains { $0.from == "parent" && $0.text.lowercased().contains("violet") })
            XCTAssertEqual(record.slots.first?.attempt, 2)
            XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.lowercased().contains("quartz") })
        }
        XCTAssertEqual(Set(record.mail.filter { $0.kind == "message" && $0.text.lowercased().contains("amber") }.map(\.from)), resume ? ["a1"] : ["a1","a2","a3"])
        XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.lowercased().contains("emerald") },
                      String(store.messages.last(where: { $0.role == .assistant })?.text.prefix(200) ?? "No final answer"))
        let thread = try XCTUnwrap(store.selected)
        for agent in record.agents {
            guard let id = agent.agentThread, let harness = agent.agentHarness else { continue }
            let messages = try await store.readAgent(agent, parent: thread)
            XCTAssertTrue(messages.contains { $0.role == .assistant && $0.text.lowercased().contains("cobalt") })
            let peer = try await store.connect(harness)
            _ = try await peer.request("thread/archive", ["threadId":id])
        }
        let peer = try await store.connect(parent)
        _ = try await peer.request("thread/archive", ["threadId":thread.threadID])
    }
}
