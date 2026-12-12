import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testGoalEditorClearsOnlyAnExplicitlyRemovedLimit() async throws {
        let runtime = #"""
        import json, sys
        goal = {"objective":"Review the project", "status":"paused", "tokensUsed":1100, "tokenBudget":50000}
        for line in sys.stdin:
            request = json.loads(line)
            if 'id' not in request: continue
            if request["method"] == "thread/goal/set":
                goal.update(request.get("params", {}))
            print(json.dumps({"id":request["id"], "result":{"goal":goal}}), flush=True)
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", runtime])
        }
        defer { store.shutdown() }
        let chat = try XCTUnwrap(DesktopSession(["id": "goal-thread"], harness: .codex))
        store.selected = chat
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[chat.id] = state
        var closed = false
        let editor = ComposerGoalEditor { closed = true }
            .frame(width: 310).environment(store).environment(DesktopPreferences(directory: try directory()))
        let window = window(editor, size: CGSize(width: 310, height: 340), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window, 0.35)
        XCTAssertEqual(store.goal?.tokenBudget, 50_000)
        _ = try visibleText(in: window, snapshot: "goal-paused")
        let fields = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }
        let budget = try XCTUnwrap(fields.first { $0.stringValue == "50000" })
        XCTAssertTrue(window.makeFirstResponder(budget))
        let input = try XCTUnwrap(budget.currentEditor() as? NSTextView)
        input.selectAll(nil)
        input.deleteBackward(nil)
        try await settle(window)
        XCTAssertEqual(store.goal?.tokenBudget, 50_000)
        XCTAssertFalse(closed)
        let save = try await renderedCenter("Save goal", in: window, snapshot: "goal-remove-limit")
        try click(save, in: window)
        try await settle(window)
        XCTAssertTrue(closed)
        XCTAssertEqual(store.goal?.status, "paused")
        XCTAssertNil(store.goal?.tokenBudget)
        XCTAssertEqual(store.goal?.objective, "Review the project")

        try await store.changeGoal(.set(objective: "Updated", budget: 20_000))
        try await store.changeGoal(.set(objective: "New plan", budget: nil))
        XCTAssertEqual(store.goal?.tokenBudget, 20_000, "An omitted budget must preserve the previous limit.")
        do {
            try await store.changeGoal(.set(objective: "Invalid", budget: 0))
            XCTFail("Accepted a zero budget")
        } catch {
            XCTAssertEqual(store.goal?.objective, "New plan")
            XCTAssertEqual(store.goal?.tokenBudget, 20_000)
        }
    }
}
