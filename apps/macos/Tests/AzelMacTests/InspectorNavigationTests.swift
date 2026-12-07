import XCTest
@testable import AzelMac

@MainActor
final class InspectorNavigationTests: XCTestCase {
    func testTabsSurviveHidingAndSwitchingChatsAndReopenAtRequestedLine() {
        let navigation = InspectorNavigation()
        navigation.visit(.chat("first"))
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
        navigation.visit(.chat("second"))
        XCTAssertTrue(navigation.pages.tabs.isEmpty)
        navigation.open(.agents, agent: "child")
        navigation.visit(.chat("first"))
        XCTAssertTrue(navigation.summaryVisible)
        XCTAssertFalse(navigation.pages.visible)
        navigation.pages.toggleVisibility()
        XCTAssertEqual(navigation.pages.selection, target)
        navigation.pages.close(target)
        XCTAssertEqual(navigation.pages.selection, .sources)
        XCTAssertEqual(navigation.pages.provider, "Workspace")
        navigation.pages.close(.sources)
        XCTAssertFalse(navigation.pages.visible)
        navigation.visit(.chat("second"))
        XCTAssertEqual(navigation.pages.agentID, "child")
    }

    func testDraftInspectorFollowsItsFirstSendAndClearsWhenTheProjectChanges() {
        let navigation = InspectorNavigation()
        navigation.visit(.draft(project: "first", directory: "/first"))
        navigation.pages.repository = "/first/child"
        navigation.open(.changes)
        navigation.visit(.draft(project: "second", directory: "/second"))
        XCTAssertNil(navigation.pages.repository)
        XCTAssertTrue(navigation.pages.tabs.isEmpty)
        navigation.pages.repository = "/second/child"
        navigation.open(.changes)
        navigation.visit(.chat("sent"), sendingDraft: true)
        XCTAssertEqual(navigation.pages.repository, "/second/child")
        XCTAssertEqual(navigation.pages.selection, .changes)
        navigation.visit(.chat("another"))
        XCTAssertNil(navigation.pages.repository)
        navigation.visit(.chat("sent"))
        XCTAssertEqual(navigation.pages.repository, "/second/child")
    }

    func testReturningToARecentRepositoryRestoresOnlyItsOwnComparison() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = ChangeBrowserModel.shared(for: folder.appendingPathComponent("left").path)
        first.filter = "notes"
        first.split = false
        let second = ChangeBrowserModel.shared(for: folder.appendingPathComponent("right").path)
        XCTAssertEqual(second.filter, "")
        XCTAssertTrue(second.split)
        let returned = ChangeBrowserModel.shared(for: first.cwd)
        XCTAssertTrue(first === returned)
        XCTAssertFalse(returned.split)
        XCTAssertEqual(returned.filter, "notes")
    }

    func testNewTabShortcutWaitsForTheChosenTab() {
        let navigation = InspectorNavigation()
        navigation.showNewTabMenu()
        XCTAssertTrue(navigation.pages.visible)
        XCTAssertTrue(navigation.pages.tabs.isEmpty)
        navigation.addingTab = false
        XCTAssertFalse(navigation.pages.visible)
        navigation.showNewTabMenu()
        navigation.open(.sources)
        navigation.addingTab = false
        XCTAssertEqual(navigation.pages.tabs, [.sources])
        XCTAssertTrue(navigation.pages.visible)
    }

    func testFileTabUsesItsOwnRootAndDeduplicatesSymlinkedPaths() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let second = root.appendingPathComponent("second", isDirectory: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("linked", isDirectory: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: second)
        let file = second.appendingPathComponent("notes.md")
        try Data("one\ntwo".utf8).write(to: file)
        let first = PreviewFile(url: file)
        let linked = PreviewFile(url: alias.appendingPathComponent("notes.md"), line: 2)
        XCTAssertEqual(first.id, linked.id)
        XCTAssertEqual(linked.workspaceDirectory(in: [root.path, second.path]), second.resolvingSymlinksInPath().path)
        var pages = InspectorPages()
        pages.open(.file(first))
        pages.open(.file(linked))
        XCTAssertEqual(pages.tabs, [.file(linked)])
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

    func testLongToolResultsKeepEveryLinkAroundBinaryData() {
        let image = String(repeating: "/9j/4AAQSkZJRgABAQ", count: 4_000)
        let prose = (0..<400).map { "Line \($0) of the página reads normally." }.joined(separator: "\n")
        let path = String(repeating: "segment/", count: 40)
        let text = """
        {"url": "https://first.example/a", "data": "\(image)", "preview": "data:image/jpeg;base64,\(image)"}
        \(prose) See https://middle.example/ü?q=1 and docs.example.org.
        \(prose) A long one: (https://long.example/\(path)end).
        Last: https://last.example/z
        """
        var sources = ConversationSources()
        sources.record(["type": "mcpToolCall", "server": "browser", "id": "read", "tool": "read",
                        "result": ["content": [["type": "text", "text": text]]]])
        let links = Set(sources.providers["browser"]?.links.keys.map(\.absoluteString) ?? [])
        XCTAssertEqual(links, ["https://first.example/a", "https://middle.example/%C3%BC?q=1",
                               "https://docs.example.org", "https://long.example/\(path)end", "https://last.example/z"])
    }
}
