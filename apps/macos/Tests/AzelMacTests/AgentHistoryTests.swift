import XCTest
@testable import AzelMac

@MainActor
final class AgentHistoryTests: XCTestCase {
    func testNativeCountsIgnoreMessagesAndRepeatedEvents() {
        var activity = ConversationActivity()
        for tool in ["spawnAgent", "sendMessage", "wait", "followupTask", "followupTask"] {
            activity.record(["type": "collabAgentToolCall", "tool": tool, "id": tool, "status": "completed",
                             "receiverThreadIds": ["worker"]])
        }
        XCTAssertEqual(activity.agents["worker"]?.taskCount, 2)
        XCTAssertEqual(activity.agents["worker"]?.reuses, 1)
    }

    func testOnlyAssignedSlotsAppearAndKeepTheirHistoryAfterRecovery() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = AgentHistory(directory: folder)
        let slots = Harness.allCases.enumerated().map { index, harness in
            AgentSlot(id: "a\(index + 1)", harness: harness, model: "model", effort: "medium")
        }
        var run = AgentRecord(parent: "codex/root", slots: slots)
        XCTAssertTrue(run.agents.isEmpty)

        run.slots[1].begin("Review the patch")
        let first = try XCTUnwrap(run.agents.first)
        XCTAssertEqual(first.slotID, "a2")
        XCTAssertEqual(first.reuses, 0)
        XCTAssertTrue(first.active)
        run.slots[1].finish(.completed, result: "Found an issue")
        run.mail = [
            AgentMail(sequence: 1, from: "parent", to: "a2", kind: "message", text: "Check the parser", sentAt: Date()),
            AgentMail(sequence: 2, from: "a2", to: "parent", kind: "completed", text: "Found an issue"),
        ]
        run.slots[1].begin("Check the fix")
        run.slots[2].begin("Build the app")
        run.mail.append(AgentMail(sequence: 3, from: "a3", to: "a2", kind: "message", text: "Build passed"))
        XCTAssertEqual(run.agents.map(\.slotID), ["a2", "a3"])
        XCTAssertNotEqual(run.agents[0].swatch, run.agents[1].swatch)
        XCTAssertTrue(ProjectPalette.swatches.contains { $0.name == first.swatch })
        history.save(run) { XCTFail($0) }
        history.flush()

        let restored = AgentHistory(directory: folder)
        let agents = try XCTUnwrap(restored.agentsByParent[run.parent]?[run.id])
        XCTAssertEqual(agents.map(\.slotID), ["a2", "a3"])
        let reviewer = agents[0]
        XCTAssertEqual(reviewer.swatch, first.swatch)
        XCTAssertEqual(reviewer.reuses, 1)
        XCTAssertEqual(reviewer.assignments.map(\.task), ["Review the patch", "Check the fix"])
        XCTAssertEqual(reviewer.assignments.map(\.status), [.completed, .interrupted])
        XCTAssertEqual(reviewer.assignments.map(\.result), ["Found an issue", ""])
        XCTAssertEqual(reviewer.assignments.map { $0.messages.map(\.text) }, [["Check the parser"], ["Build passed"]])
        XCTAssertEqual(agents[1].assignments.first?.messages.first?.text, "Build passed")
        XCTAssertNotNil(reviewer.assignments[0].duration)
        XCTAssertNil(reviewer.assignments[1].duration)
    }

    func testLegacyReportsAndTranscriptBoundariesSurviveSteering() throws {
        let slot = AgentSlot(id: "a1", harness: .claude, model: "model", effort: "medium", task: "Review",
                             result: "Approved", status: .completed, attempt: 2)
        let record = AgentRecord(slots: [slot], mail: [
            AgentMail(sequence: 1, from: "a1", to: "parent", kind: "completed", text: "Built"),
            AgentMail(sequence: 2, from: "a1", to: "parent", kind: "completed", text: "Approved"),
        ])
        let restored = try JSONDecoder().decode(AgentRecord.self, from: JSONEncoder().encode(record))
        let agent = try XCTUnwrap(restored.agents.first)
        XCTAssertEqual(agent.assignments.map(\.result), ["Built", "Approved"])
        XCTAssertEqual(agent.reuses, 1)
        let history = [
            request("1", task: "Build"),
            ChatMessage(id: "tool", role: .tool, text: "OK", title: "Command", toolKind: .command),
            ChatMessage(id: "update", role: .tool, text: "Notes", title: "Agent update", toolKind: .agent),
            ChatMessage(id: "done", role: .separator, text: "Took 1m", title: ""),
            request("2", task: "Review"),
            ChatMessage(id: "3", role: .assistant, text: "Approved", title: "Azel")
        ]
        let transcript = AgentTranscript(history, agent: agent)
        XCTAssertEqual(transcript.sections[1]?.task, "Build")
        XCTAssertEqual(transcript.sections[1]?.toolCount, 1)
        XCTAssertEqual(transcript.sections[2]?.task, "Review")
        let second = try XCTUnwrap(transcript.sections[2])
        XCTAssertEqual(transcript.turns[second.turns].flatMap(\.messages).map(\.text), ["Review", "Approved"])
        XCTAssertEqual(transcript.turns.flatMap(\.messages).map(\.id), ["1", "tool", "update", "2", "3"])

        // Do not label the sole remaining transcript as the first task after a failed launch.
        let partial = AgentTranscript([request("2", task: "Review")], agent: agent)
        XCTAssertNil(partial.sections[1])
        XCTAssertEqual(partial.sections[2]?.task, "Review")
    }

    private func request(_ id: String, task: String) -> ChatMessage {
        ChatMessage(id: id, role: .user, text: "You are Azel subagent a1, working for parent.\nTask from parent:\n\(task)", title: "You")
    }
}
