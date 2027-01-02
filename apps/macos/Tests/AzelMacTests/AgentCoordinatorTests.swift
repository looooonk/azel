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

    func testRepeatedFollowupsReuseTheSameSlot() async throws {
        let store = try fixture()
        let run = try AgentRun(store: store, plan: store.agentPlan, choices: store.composerChoices, directory: "/", roots: [], original: "")
        defer { run.close() }

        // Simulate completion on the main actor before any provider can launch.
        _ = try await run.perform("azel_spawn_agent", sender: "parent", args: ["slot": "a1", "task": "First task"])
        run.record.slots[0].thread = "child"
        for attempt in 2...12 {
            run.finish("a1", status: attempt == 10 ? .failed : .completed, result: "Previous report")
            let task = "Task \(attempt)"
            let reply = try await run.perform("azel_followup", sender: "parent", args: ["slot": "a1", "task": task])
            XCTAssertEqual(reply["attempt"] as? Int, attempt)
            XCTAssertEqual(run.record.slots[0].thread, "child")
            XCTAssertEqual(run.record.slots[0].task, task)
            XCTAssertEqual(run.record.slots[0].status, .starting)
        }

        do {
            _ = try await run.perform("azel_followup", sender: "parent", args: ["slot": "a1", "task": "Overlap"])
            XCTFail("Accepted a follow-up while the previous assignment was starting")
        } catch is DesktopError {}
    }

    func testLongRunMailAndStalledSlotRecovery() async throws {
        let store = try fixture()
        let run = try AgentRun(store: store, plan: store.agentPlan, choices: store.composerChoices,
                               directory: "/", roots: [], original: "")
        defer { run.close() }
        run.record.slots[0].begin("First")
        run.record.slots[0].thread = "original"
        run.record.slots[0].status = .running
        for i in 1...1000 {
            _ = try await run.perform("azel_send_message", sender: "a1", args: ["to": "parent", "message": "\(i)"])
        }
        let mail = try await run.perform("azel_wait", sender: "parent", args: ["after": 998])
        XCTAssertEqual((mail["messages"] as? [JSONObject])?.compactMap { $0["text"] as? String }, ["999", "1000"])
        XCTAssertFalse(run.hasMail("parent"))

        run.progress["a1"] = AgentProgress(lastActivity: .now - .seconds(73 * 3600), activity: "commandExecution")
        run.checkProgress()
        let wake = try await run.perform("azel_wait", sender: "parent", args: ["timeout_ms": 0])
        XCTAssertEqual((wake["alerts"] as? [String])?.count, 1)
        run.checkProgress()
        XCTAssertTrue(run.alerts.isEmpty)
        XCTAssertEqual(run.record.slots[0].status, .running)

        let args = ["slot": "a1"]
        _ = try await run.perform("azel_interrupt_agent", sender: "parent", args: args)
        _ = try await run.perform("azel_followup", sender: "parent", args: ["slot": "a1", "task": "Resume"])
        XCTAssertEqual(run.record.slots[0].thread, "original")
        run.finish("a1", status: .failed, result: "Resume failed")
        _ = try await run.perform("azel_followup", sender: "parent", args: ["slot": "a1", "task": "Recover", "fresh": true])
        XCTAssertNil(run.record.slots[0].thread)
        XCTAssertEqual(run.record.agents.first?.previousThreads, ["original"])
        XCTAssertEqual(run.record.agents.first?.assignments.map(\.status), [.interrupted, .failed, .starting])
    }

    func testApprovalWakesParentWithoutAnsweringForTheUser() async throws {
        let store = try fixture()
        let run = try AgentRun(store: store, plan: store.agentPlan, choices: store.composerChoices,
                               directory: "/", roots: [], original: "")
        defer { run.close() }
        run.record.slots[0].begin("Check")
        run.record.slots[0].thread = "child"
        run.progress["a1"] = AgentProgress()
        let peer = RuntimePeer(harness: .claude, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        let params: JSONObject = ["threadId": "child", "command": "private command"]
        let request: JSONObject = ["id": "check", "method": "item/commandExecution/requestApproval", "params": params]
        await run.receive(request, role: "a1", peer: peer, time: 1)
        let wake = try await run.perform("azel_wait", sender: "parent", args: ["timeout_ms": 0])
        XCTAssertEqual(wake["alerts"] as? [String], ["a1 is waiting for user approval in Azel."])
        XCTAssertEqual(run.summary(run.record.slots[0])["waitingFor"] as? String, "userApproval")
        XCTAssertEqual(store.approvals.count, 1)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(wake))
        run.interrupt("a1")
        XCTAssertTrue(store.approvals.isEmpty)
    }

    func testInterruptedHistoryRestoresWithoutRelaunching() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try fixture()
        var record = AgentRecord(parent: "codex/root", slots: try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        record.slots[0].begin("Check the build")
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
        store.agentPlan.rows[0].count = 30
        XCTAssertEqual(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices).last?.id, "a32")
        store.agentPlan.rows[0].count = Int.max
        XCTAssertThrowsError(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        store.agentPlan.rows[0].count = 1
        store.agentPlan.rows[0].model = "missing"
        XCTAssertThrowsError(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices))
        store.agentPlan.mode = .disabled
        XCTAssertTrue(try store.agentPlan.resolve(store.catalog, parent: store.composerChoices).isEmpty)
    }

    func testConfiguredPickerAndComposer() async throws {
        try await checkPicker(configured: true, scheme: .dark)
    }

    func testQuickAddAndRemoveInEmptyPicker() async throws {
        try await checkPicker(configured: false, scheme: .light)
    }

    private func checkPicker(configured: Bool, scheme: ColorScheme) async throws {
        _ = NSApplication.shared
        let store = try fixture()
        if !configured { store.agentPlan = AgentPlan() }
        let efforts = ["low", "medium", "high"].map { ["reasoningEffort": $0] }
        store.catalog[.codex] = [try XCTUnwrap(ModelChoice(["model": "gpt-6-luna", "displayName": "GPT-6 Luna",
                                                           "supportedReasoningEfforts": efforts]))]
        store.catalog[.claude]?.append(try XCTUnwrap(ModelChoice(["model": "haiku", "displayName": "Haiku 5.5",
                                                                 "supportedReasoningEfforts": efforts])))
        store.harness = .claude
        store.applyCatalog()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let view = VStack {
            Spacer()
            ComposerView().padding(16)
        }.frame(width: 680, height: 590).background(PanelColor.canvas).popupHost()
            .environment(store).environment(DesktopNavigation()).environment(prefs).environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -12000, y: 0, width: 680, height: 590), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(220))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            try clickTestWindow(window, at: CGPoint(x: x, y: y))
            try await settle()
        }

        func snapshot(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["AZEL_AGENT_SNAPSHOT"] else { return }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let url = URL(fileURLWithPath: path)
            try data.write(to: name.isEmpty ? url : url.deletingLastPathComponent().appendingPathComponent(name + ".png"))
        }

        try await settle()
        try snapshot(configured ? "composer" : "composer-light")
        try await click(189, 132)
        if !configured {
            try snapshot("empty")
            try await click(443, 265) // Add Codex with its default model.
            XCTAssertEqual(store.agentPlan.rows.map(\.model), ["gpt-6-luna"])
            XCTAssertEqual(store.agentPlan.mode, .selected)
            XCTAssertTrue(store.agentPlan.required)
            try await click(398, 265)
            XCTAssertEqual(store.agentPlan, AgentPlan())
            try await click(419, 306)
            try await click(220, 174) // Off
            XCTAssertEqual(store.agentPlan.mode, .disabled)

            // A long catalog should scroll without moving the Add button or slider out of reach.
            for i in 1...12 {
                store.catalog[.codex]?.append(try XCTUnwrap(ModelChoice(["model": "test-\(i)", "supportedReasoningEfforts": efforts])))
            }
            try await settle()
            try await click(224, 265)
            try snapshot("long-catalog")
            try await click(184, 171)
            try await click(431, 451)
            XCTAssertEqual(store.agentPlan.rows.first?.effort, "low")
            XCTAssertEqual(store.agentPlan.mode, .selected)
            return
        }

        try snapshot("")
        try await click(443, 220)
        XCTAssertEqual(store.agentPlan.rows.map(\.count), [2, 2])
        try await click(398, 220)
        XCTAssertEqual(store.agentPlan.rows.map(\.count), [1, 2])
        try await click(420, 306)
        try snapshot("options")
        try await click(228, 252)
        XCTAssertFalse(store.agentPlan.required)
        try await click(246, 220)
        try snapshot("editor")
        try await click(213, 268) // Haiku
        try await click(184, 206) // Low effort
        XCTAssertEqual(store.agentPlan.rows.first?.model, "haiku")
        XCTAssertEqual(store.agentPlan.rows.first?.effort, "low")
        try await click(231, 167) // Add another model
        try snapshot("adding")
        try await click(224, 262) // Opus
        try await click(431, 299) // Add
        XCTAssertEqual(store.agentPlan.rows.filter { $0.harness == .claude }.map(\.model), ["haiku", "opus"])
        try snapshot("multiple")
    }
}
