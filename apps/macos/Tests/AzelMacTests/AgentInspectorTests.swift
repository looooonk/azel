import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testAgentPreviewFlowsAcrossParagraphsAndDisplayMath() {
        let text = "\n## Result\r\n\r\n**Bound**\n\n$$\n x^2 + y^2 = 1\n$$\n\nNext\tstep"
        XCTAssertEqual(AgentPreview.summary(text, cwd: "/tmp"), "Result Bound $$ x^2 + y^2 = 1 $$ Next step")
        XCTAssertEqual(AgentPreview.summary(" \n\n > \n\n", cwd: "/tmp"), "")
    }

    func testAgentInspectorShowsCompactLabelsWithoutFinishedHeading() async throws {
        let active = DesktopAgent(id: "proof", agentHarness: .claude, nativeTaskIDs: ["first"],
                                  name: "Proof", summary: "## Checking the bound\n\n$$\n x^2 + y^2 = 1\n$$",
                                  model: "claude-opus-5-6", effort: "xhigh")
        let finished = DesktopAgent(id: "review", agentHarness: .codex, nativeTaskIDs: ["first", "second"],
                                    name: "Reviewer", status: "completed",
                                    summary: "**Review complete**\n\nBoth cases passed.",
                                    model: "gpt-6-luna", effort: "medium")
        let view = AgentList(agents: [active, finished]) { _ in }
            .environment(DesktopStore()).font(DesktopFont.callout)
        let window = window(view, size: CGSize(width: 324, height: 360), backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "agent-list").map(\.0).joined(separator: " ")
        XCTAssertFalse(labels.contains("Finished"), labels)
        XCTAssertTrue(labels.contains("Claude Opus 5.6"), labels)
        XCTAssertTrue(labels.contains("2 tasks"), labels)
        XCTAssertTrue(labels.contains("Both cases passed"), labels)
        XCTAssertFalse(labels.contains("Claude Code") || labels.contains("Reuse"), labels)
    }

    func testAgentInspectorExpandsReportsAndNavigatesBetweenTasks() async throws {
        var slot = AgentSlot(id: "a2", harness: .codex, model: "gpt-6-luna", effort: "medium", name: "Reviewer")
        var run = AgentRecord(slots: [slot])
        var messages: [ChatMessage] = []
        for (index, task) in ["Check the parser", "Check the formatter"].enumerated() {
            let reply = index == 0 ? "Parser passed" : "Formatter passed"
            slot.begin(task)
            slot.finish(.completed, result: reply)
            if index == 0 {
                run.mail.append(AgentMail(sequence: 1, from: "parent", to: slot.id, kind: "message", text: "Include empty inputs"))
            }
            run.mail.append(AgentMail(sequence: index + 2, from: slot.id, to: "parent", kind: "completed", text: reply))
            messages += [
                ChatMessage(id: "task\(index)", role: .user, text: "You are Azel subagent a2, working for parent.\nTask from parent:\n\(task)", title: "You"),
                ChatMessage(id: "reply\(index)", role: .assistant, text: reply, title: "Azel"),
                ChatMessage(id: "end\(index)", role: .separator, text: "Took 5s", title: "")
            ]
        }
        run.slots[0] = slot
        let agent = try XCTUnwrap(run.agents.first)
        let prefs = DesktopPreferences(directory: try directory())
        let transcript = AgentTranscript(messages, agent: agent)
        let view = AgentHistoryView(agent: agent, cwd: "/tmp", transcript: transcript, error: nil)
            .environment(prefs).environment(DesktopStore()).font(DesktopFont.callout)
        let window = window(view, size: CGSize(width: 324, height: 550), backingScale: 2)
        defer { window.orderOut(nil) }
        let summary = try await renderedCenter("Parser passed", in: window, snapshot: "agent-timeline")
        XCTAssertTrue(try visibleText(in: window, matching: "Reused").isEmpty)
        try click(summary, in: window)
        _ = try await renderedCenter("Include empty inputs", in: window, snapshot: "agent-expanded")
        let last = try XCTUnwrap(visibleText(in: window, matching: "View transcript").map(\.1).min { $0.y < $1.y })
        try click(last, in: window)
        _ = try await renderedCenter("Check the formatter", in: window, snapshot: "agent-task")
        XCTAssertTrue(try visibleText(in: window, matching: "Check the parser").isEmpty)
        try click(await renderedCenter("Transcript", in: window), in: window)
        _ = try await renderedCenter("Check the parser", in: window, snapshot: "agent-transcript")
        _ = try await renderedCenter("Check the formatter", in: window)
        XCTAssertTrue(try visibleText(in: window, matching: "Reused").isEmpty)
    }
}
