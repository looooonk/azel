import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class AgentCoordinatorTests: XCTestCase {
    private func fixture() throws -> DesktopStore {
        let store = DesktopStore()
        for (harness, id, name) in [(Harness.claude, "opus", "Opus 5.6"), (.antigravity, "gemini-4-hydrogen", "Gemini 4 Hydrogen")] {
            let levels = ["low", "medium", "high"].map { ["reasoningEffort": $0] }
            let choice = try XCTUnwrap(ModelChoice(["model": id, "displayName": name, "resolvedModel": id == "opus" ? "claude-opus-5-6" : id,
                                                   "defaultReasoningEffort": "medium", "supportedReasoningEfforts": levels]))
            store.catalog[harness] = [choice]
            store.agentPlan.rows.append(.init(harness: harness, model: id, effort: id == "opus" ? "high" : "medium", count: id == "opus" ? 1 : 2))
        }
        store.agentPlan.mode = .selected
        return store
    }

    func testExactRosterAndPermissionMapping() async throws {
        let store = try fixture()
        store.permission = "Read only"
        let slots = try store.agentPlan.resolve(store.catalog, parent: store.composerChoices)
        XCTAssertEqual(slots.map(\.id), ["a1", "a2", "a3"])
        XCTAssertEqual(slots.map(\.model), ["claude-opus-5-6", "gemini-4-hydrogen", "gemini-4-hydrogen"])
        XCTAssertTrue(slots.allSatisfy { $0.choices(parent: store.composerChoices, review: false).planMode })
        store.agentPlan.rows[0].effort = "ultracode"
        XCTAssertThrowsError(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
    }

    func testMailWakeupReplayAndUnauthorizedSpawns() async throws {
        let store = try fixture()
        let run = try AgentRun(store: store, plan: store.agentPlan, choices: store.composerChoices, directory: "/", roots: [], original: "")
        run.record.slots[0].status = .running
        for (sender, slot) in [("a1","a2"), ("parent","a4"), ("parent","a1")] {
            do {
                _ = try await run.perform("azel_spawn_agent", sender: sender, args: ["slot":slot, "task":"other"])
                XCTFail("Invalid allocation accepted")
            } catch is DesktopError {}
        }
        let wait = Task { try await run.perform("azel_wait", sender: "a1", args: ["timeout_ms":2000]) }
        await Task.yield()
        _ = try await run.perform("azel_send_message", sender: "parent", args: ["to":"a1","message":"report"])
        let result = try await wait.value
        XCTAssertEqual((result["messages"] as? [JSONObject])?.first?["text"] as? String, "report")
        XCTAssertFalse(run.hasMail("a1"))
        XCTAssertTrue(run.hasMail("a1", after: 0))
        run.close()
        XCTAssertEqual(run.record.slots.map(\.status), [.interrupted, .unused, .unused])
    }

    func testInterruptedHistoryRestoresWithoutRelaunching() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try fixture()
        var record = AgentRecord(parent: "codex/root", slots: try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        record.slots[0].status = .running
        record.slots[0].thread = "child"
        let history = AgentHistory(directory: directory)
        history.save(record) { XCTFail($0) }
        history.flush()
        let restored = AgentHistory(directory: directory)
        XCTAssertEqual(restored.records[record.id]?.slots.first?.status, .interrupted)
        XCTAssertEqual(restored.children, ["claude/child"])
    }

    func testEnforcementAndCancellation() async throws {
        let store = try fixture()
        let parent = try XCTUnwrap(DesktopSession(["id": "parent", "cwd": "/"], harness: .codex))
        let run = try AgentRun(store: store, plan: store.agentPlan, choices: store.composerChoices,
                               directory: "/", roots: [], original: "Check this.")
        // Keep all scheduling on this actor until close. No provider is launched.
        run.peers["parent"] = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        run.attach(parent)
        run.record.slots[0].status = .completed
        run.advance()
        XCTAssertEqual(run.reminders, 1)
        XCTAssertTrue(run.reviewSlots.isEmpty)
        run.continuing = false
        run.advance()
        XCTAssertEqual(run.reviewSlots, ["a2", "a3"])
        XCTAssertEqual(run.record.slots.map(\.attempt), [0, 1, 1])
        run.cancel()
        XCTAssertNil(store.agentRuns[parent.id])
        XCTAssertEqual(run.record.slots.map(\.status), [.completed, .interrupted, .interrupted])
        await Task.yield()
        XCTAssertTrue(run.peers.isEmpty)
    }

    func testDraftHistoryAndModelValidation() async throws {
        let store = try fixture()
        let plan = store.agentPlan
        let draft = WorkspaceLocation(store)
        store.newChat(in: nil)
        XCTAssertEqual(store.agentPlan.mode, .automatic)
        draft.open(in: store)
        XCTAssertEqual(store.agentPlan, plan)
        store.agentPlan.rows[0].count = AgentPlan.limit
        XCTAssertThrowsError(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        store.agentPlan.rows[0].count = 1
        store.agentPlan.rows[0].model = "missing"
        XCTAssertThrowsError(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        store.agentPlan.mode = .disabled
        XCTAssertTrue(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices).isEmpty)
    }

    func testConfiguredPickerAndComposer() async throws {
        _ = NSApplication.shared
        let store = try fixture()
        store.harness = .claude
        store.applyCatalog()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let view = VStack {
            Spacer()
            ComposerView().padding(16)
        }.frame(width: 680, height: 590).background(PanelColor.canvas).popupHost()
            .environment(store).environment(DesktopNavigation()).environment(prefs).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -12000, y: 0, width: 680, height: 590), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        try clickTestWindow(window, at: CGPoint(x: 189, y: 132))
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 5000)
        if let path = ProcessInfo.processInfo.environment["AZEL_AGENT_SNAPSHOT"] {
            try data.write(to: URL(fileURLWithPath: path))
        }
        try clickTestWindow(window, at: CGPoint(x: 222, y: 374))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.agentPlan.rows.map(\.count), [2, 2])
        try clickTestWindow(window, at: CGPoint(x: 180, y: 235))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(store.agentPlan.required)
    }
}
