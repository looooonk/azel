import XCTest
@testable import AzelMac

@MainActor
final class InspectorNavigationTests: XCTestCase {
    func testTabsSurviveHidingAndSwitchingChatsAndReopenAtRequestedLine() {
        let navigation = InspectorNavigation()
        navigation.visit(chat: "first")
        navigation.summaryVisible = true
        let url = URL(fileURLWithPath: "/workspace/file.swift")
        navigation.open(.sources, provider: "Workspace")
        navigation.open(.file(PreviewFile(url: url)))
        let target = InspectorTab.file(PreviewFile(url: url, line: 24))
        navigation.open(target)
        XCTAssertEqual(navigation.pages.tabs, [.sources, target])
        navigation.pages.maximized = true
        navigation.pages.toggleVisibility()
        XCTAssertFalse(navigation.pages.visible)
        XCTAssertFalse(navigation.pages.maximized)
        navigation.visit(chat: "second")
        XCTAssertTrue(navigation.pages.tabs.isEmpty)
        navigation.open(.agents, agent: "child")
        navigation.visit(chat: "first")
        XCTAssertTrue(navigation.summaryVisible)
        XCTAssertFalse(navigation.pages.visible)
        navigation.pages.toggleVisibility()
        XCTAssertEqual(navigation.pages.selection, target)
        navigation.pages.close(target)
        XCTAssertEqual(navigation.pages.selection, .sources)
        XCTAssertEqual(navigation.pages.provider, "Workspace")
        navigation.pages.close(.sources)
        XCTAssertFalse(navigation.pages.visible)
        navigation.visit(chat: "second")
        XCTAssertEqual(navigation.pages.agentID, "child")
    }

    func testMarkdownCitationsResolveLocalDestinationsAndIgnoreExampleCode() {
        var sources = ConversationSources()
        sources.record(["type": "agentMessage", "text": """
        See [Project notes](notes.md), or [the guide](https://example.org/guide?q=x).
        `https://code.example/hidden`
        ```text
        https://sample.example/hidden
        ```
        """], cwd: "/workspace")
        let links = sources.providers["Cited links"]?.sortedLinks ?? []
        XCTAssertEqual(links.map(\.url.absoluteString).sorted(), ["file:///workspace/notes.md", "https://example.org/guide?q=x"])
    }

    func testAResumedAgentReturnsToTheWorkingGroup() {
        var activity = ConversationActivity()
        for kind in ["started", "completed", "interacted"] {
            activity.record(["type": "subAgentActivity", "kind": kind, "agentThreadId": "worker"])
        }
        XCTAssertEqual(activity.agents["worker"]?.active, true)
    }

    func testToolWithNoDestinationOpensItsOwnReadableResult() {
        var sources = ConversationSources()
        sources.record(["type": "mcpToolCall", "server": "codex_apps", "id": "run", "tool": "status",
                        "result": ["content": [["text": "Completed the check."], ["data": "unneeded binary data"]]]])
        let action = sources.providers["ChatGPT App Tools"]?.actions["run"]
        XCTAssertEqual(action?.label, "status")
        XCTAssertEqual(action?.detail, "text: Completed the check.")
    }
}
