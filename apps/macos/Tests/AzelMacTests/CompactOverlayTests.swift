import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testEscapeDismissesVisibleConversationDetailsAndLeavesTheDraftIntact() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let store = DesktopStore()
        store.cwd = root.path
        store.draft = "A draft"
        let navigation = DesktopNavigation()
        let inspector = navigation.inspector
        let view = ChatWorkspace(inspector: inspector).workspaceEscapeHost()
            .environment(store).environment(navigation).environment(prefs).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 392, height: 480), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let content = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: content).compactMap { $0 as? MessageEditor.Editor }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        inspector.summaryVisible = true
        _ = try await renderedCenter("View all", in: window, snapshot: "details-over-editor")
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)
        XCTAssertFalse(inspector.summaryVisible)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(store.draft, "A draft")
    }
}

extension FilePreviewTests {
    func testTakingOverAParentApprovalShowsOriginalChoicesInACompactWindow() async throws {
        let store = DesktopStore()
        store.started = true
        store.catalogFailures = Set(Harness.allCases)
        store.selected = DesktopSession(["id": "sample"], harness: .codex)
        let review = AgentApproval(slot: "a1", connection: ObjectIdentifier(store), turn: "turn", attempt: 1, details: [:])
        store.approvals = [ApprovalPrompt(id: "codex:1", source: .server(id: 1, method: "request"), harness: .codex,
                                          threadID: "sample", title: "Review command", detail: "List directory",
                                          choices: ["decline", "accept"], form: nil, requestedPermissions: [:], review: review)]
        store.updateDisplay()
        let prefs = DesktopPreferences(directory: try directory())
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector)
            .environment(store).environment(navigation).environment(prefs).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 380, height: 480), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let button = try await renderedCenter("Take over", in: window)
        try click(button, in: window)
        _ = try await renderedCenter("Review command", in: window)
        XCTAssertNil(store.approval?.review)
        XCTAssertEqual(store.approval?.choices, ["decline", "accept"])
    }

    func testAnApprovalNeverFadesOverTheNextRequest() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let store = DesktopStore()
        store.started = true
        store.catalogFailures = Set(Harness.allCases)
        store.selected = DesktopSession(["id": "sample", "name": "Review commands"], harness: .codex)
        store.messages = WorkspacePerformanceTests.transcript(turns: 2)
        store.busy = true
        store.draft = "Keep my draft"
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector)
            .environment(store).environment(navigation).environment(prefs).environment(\.desktopMotion, .linear(duration: 0.7))
        func prompt(_ name: String) -> ApprovalPrompt {
            ApprovalPrompt(id: name, source: .server(id: 1, method: "request"), harness: .codex,
                           threadID: "sample", title: name, detail: "List \(name) directory",
                           choices: ["decline", "accept", "acceptForSession", "cancel"], form: nil, requestedPermissions: [:])
        }
        store.approval = prompt("Artifacts")
        let window = window(view, size: CGSize(width: 380, height: 480), acceptsKeys: true)
        defer { window.orderOut(nil) }
        _ = try await renderedCenter("Artifacts", in: window)
        store.approval = prompt("Reports")
        try await settle(window, 0.23)
        let labels = try visibleText(in: window, snapshot: "approval-switch").map(\.0)
        XCTAssertFalse(labels.contains { $0.contains("Artifacts") }, "\(labels)")
        XCTAssertTrue(labels.contains { $0.contains("Reports") }, "\(labels)")
        try await settle(window, 0.8)
        store.approval = nil
        try await settle(window, 0.15)
        let closed = try visibleText(in: window, snapshot: "approval-close").map(\.0)
        XCTAssertFalse(closed.contains { $0.contains("Reports") }, "\(closed)")
    }
}
