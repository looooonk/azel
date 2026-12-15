import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension RuntimeLifecycleTests {
    func testParallelToolsSettleIndependentlyAndStopsDoNotLeaveRunningIcons() throws {
        for source in Harness.allCases {
            let store = DesktopStore()
            let session = try XCTUnwrap(DesktopSession(["id": "active"], harness: source))
            let state = ThreadViewState()
            store.threadStates[session.id] = state
            store.selected = session
            func emit(_ method: String, _ fields: JSONObject) {
                store.receive(["method": method, "params": fields.merging(["threadId": session.threadID]) { $1 }], from: source)
            }
            let command = ["type": "commandExecution", "id": "shell", "command": "pwd", "status": "inProgress"]
            let search = ["type": "webSearch", "id": "web", "query": "Swift"]
            emit("turn/started", ["turn": ["id": "t"]])
            emit("item/started", ["item": command])
            emit("item/started", ["item": search])
            XCTAssertEqual(store.messages.map(\.progress), [.running, .running])
            emit("item/completed", ["item": search])
            XCTAssertEqual(store.messages.map(\.progress), [.running, .finished])
            emit("turn/completed", ["turn": ["id": "t", "status": "interrupted"]])
            XCTAssertEqual(store.messages.filter { $0.role == .tool }.map(\.progress), [.stopped, .finished])
            let turn: JSONObject = ["id": "t", "status": "interrupted", "items": [command, search]]
            let restored = ThreadHistory(["turns": [turn]])
            XCTAssertEqual(restored.items.filter { $0.role == .tool }.map(\.progress), [.stopped, .finished])
        }
    }
}

extension FilePreviewTests {
    func testMixedCommandResultsKeepTheFailureIconAndUsualTitle() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let calls = [
            ChatMessage(id: "1", role: .tool, text: "", title: "pwd", toolKind: .command, toolStatus: "completed"),
            ChatMessage(id: "2", role: .tool, text: "", title: "ls missing", toolKind: .command, toolStatus: "failed"),
        ]
        let summary = ToolSummary(calls)
        XCTAssertEqual(summary.kind, .command)
        XCTAssertEqual(summary.progress, .failed)

        let root = ToolGroup(calls: calls, cwd: "/tmp").padding().environment(prefs)
        let window = window(root, size: CGSize(width: 320, height: 120))
        defer { window.orderOut(nil) }
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "mixed-command-results")
        XCTAssertTrue(labels.contains { $0.0.contains("Ran commands") })
    }

    func testOnlyRunningToolIconsAnimateInAnExpandedGroup() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let calls = [
            ChatMessage(id: "1", role: .tool, text: "", title: "Read Package.swift", toolKind: .read, toolStatus: "completed"),
            ChatMessage(id: "2", role: .tool, text: "", title: "swift build", toolKind: .command, toolStatus: "inProgress"),
            ChatMessage(id: "3", role: .tool, text: "", title: "Command failed (ls missing)", toolKind: .command, toolStatus: "failed"),
        ]
        for motion in [Animation.default, nil] {
            let root = ToolGroup(calls: calls, cwd: "/tmp").padding(18).environment(prefs).environment(\.desktopMotion, motion)
            let window = window(root, size: CGSize(width: 360, height: 150))
            defer { window.orderOut(nil) }
            try await settle(window)
            let layers = descendants(of: try XCTUnwrap(window.contentView)).flatMap { $0.layer?.sublayers ?? [] }
            let rings = layers.filter { $0.animation(forKey: "toolRotation") != nil }
            XCTAssertEqual(rings.count, motion == nil ? 0 : 2)
            var environment = EnvironmentValues()
            environment.colorScheme = .dark
            for ring in rings {
                XCTAssertEqual(ring.bounds.size, CGSize(width: 9, height: 9))
                XCTAssertEqual((ring as? CAShapeLayer)?.strokeColor, PanelColor.secondaryInk.resolve(in: environment).cgColor)
            }
            let labels = try visibleText(in: window, snapshot: motion == nil ? "tool-status-static" : "tool-status")
            XCTAssertTrue(labels.contains { $0.0.contains("Running commands") })
        }
    }
}
