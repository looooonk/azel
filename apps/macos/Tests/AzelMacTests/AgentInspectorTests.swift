import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testAgentInspectorShowsReuseAndNavigatesBetweenTasks() async throws {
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
        try click(summary, in: window)
        _ = try await renderedCenter("Include empty inputs", in: window, snapshot: "agent-expanded")
        let last = try XCTUnwrap(visibleText(in: window, matching: "View transcript").map(\.1).min { $0.y < $1.y })
        try click(last, in: window)
        _ = try await renderedCenter("Check the formatter", in: window, snapshot: "agent-task")
        XCTAssertTrue(try visibleText(in: window, matching: "Check the parser").isEmpty)
        try click(await renderedCenter("Transcript", in: window), in: window)
        _ = try await renderedCenter("Check the parser", in: window, snapshot: "agent-transcript")
        _ = try await renderedCenter("Check the formatter", in: window)
    }
}
