import XCTest
@testable import AzelMac

final class ToolGroupPresentationTests: XCTestCase {
    private func call(_ kind: ToolKind, title: String = "", status: String? = "completed", id: String = UUID().uuidString,
                      assets: [TranscriptAsset] = [], agents: [DesktopAgent] = []) -> ChatMessage {
        ChatMessage(id: id, role: .tool, text: "", title: title, toolKind: kind, assets: assets, toolStatus: status, agents: agents)
    }

    private func title(_ calls: ChatMessage...) -> String { ToolGroupPresentation(calls).title }

    func testTitleOfOneCallFollowsItsOutcome() {
        XCTAssertEqual(title(call(.command, title: "pwd")), "Ran a command")
        XCTAssertEqual(title(call(.command, title: "pwd", status: "inProgress")), "Running a command")
        XCTAssertEqual(title(call(.command, title: "pwd", status: "failed")), "Command failed")
        XCTAssertEqual(title(call(.command, title: "pwd", status: "declined")), "Tool call declined")
        XCTAssertEqual(title(call(.command, title: "pwd", status: "interrupted")), "Tool call stopped")
        XCTAssertEqual(title(call(.other, title: "lookup")), "lookup")
        XCTAssertEqual(title(call(.other, title: "lookup", status: "inProgress")), "Running lookup")
        XCTAssertEqual(title(call(.other, title: "lookup", status: "failed")), "lookup failed")
        XCTAssertEqual(title(call(.other, status: "failed")), "Tool call failed")
        XCTAssertEqual(title(call(.edit)), ToolKind.edit.summary)
    }

    func testTitleOfSeveralCallsNamesEachKindOnceUnlessTheirOutcomesAreCounted() {
        XCTAssertEqual(title(call(.read), call(.command), call(.read)),
                       ToolKind.read.summary + ", " + ToolKind.command.summary.lowercased())
        XCTAssertEqual(title(call(.image), call(.image)), "Viewed 2 images")
        XCTAssertEqual(title(call(.command), call(.command, status: "inProgress")), "Running commands")
        XCTAssertEqual(title(call(.read), call(.read, status: "interrupted")), "1 stopped · 1 finished")
    }

    func testAgentActionNeedsAgentsAndOnlyAgentCalls() {
        let first = DesktopAgent(id: "1", name: "Ada"), second = DesktopAgent(id: "2", name: "Grace")
        let started = ToolGroupPresentation([call(.agent, title: "Started working", agents: [first]),
                                             call(.agent, title: "Started working", agents: [second, first])])
        XCTAssertEqual(started.agents, [first, second])
        XCTAssertEqual(started.finishedAgentAction, "started working")
        XCTAssertEqual(started.title, [first.name, second.name].formatted(.list(type: .and)) + " started working")

        let running = ToolGroupPresentation([call(.agent, title: "Finished working", status: "inProgress", agents: [first])])
        XCTAssertEqual(running.agentAction, "finished working")
        XCTAssertNil(running.finishedAgentAction)
        XCTAssertEqual(running.title, "Agent tool running")

        XCTAssertNil(ToolGroupPresentation([call(.agent, title: "Started working")]).agentAction)
        XCTAssertNil(ToolGroupPresentation([call(.agent, title: "Started working", agents: [first]), call(.command)]).agentAction)
    }

    func testMediaKeepsRepeatedViewsButShowsOtherAssetsOnce() {
        let image = TranscriptAsset(address: "shot.png", mime: "image/png")
        let file = TranscriptAsset(address: "notes.txt", mime: "text/plain")
        let views = ToolGroupPresentation([call(.image, assets: [image]), call(.image, assets: [image])])
        XCTAssertTrue(views.isGallery)
        XCTAssertEqual(views.media, [image, image])

        let mixed = ToolGroupPresentation([call(.other, assets: [image, file]), call(.other, assets: [file, image]),
                                           call(.read, assets: [file])])
        XCTAssertFalse(mixed.isGallery)
        XCTAssertEqual(mixed.media, [image, file])
        XCTAssertFalse(ToolGroupPresentation([call(.image, status: "failed", assets: [image])]).isGallery)
    }

    func testWorkDurationLeavesOutTheRestOfTheLabel() {
        func ending(_ text: String) -> ChatMessage { ChatMessage(id: "end", role: .separator, text: text, title: "") }
        XCTAssertEqual(ending("Took 3m 04s · 52 tok/s").workDuration, "3m 04s")
        XCTAssertEqual(ending("Took 9s").workDuration, "9s")
        XCTAssertTrue(ending("Took 9s").reportsWorkDuration)
        XCTAssertFalse(ending("Interrupted · Took 9s").reportsWorkDuration)
    }
}
