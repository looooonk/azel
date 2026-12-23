import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class AgentDefaultsTests: XCTestCase {
    /// Finishes every turn at once and reports the inputs it was sent. It offers no models.
    private static let runtime = #"""
    import json, sys
    def send(obj):
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
    inputs = []
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        method, params, result = message["method"], message.get("params", {}), {}
        if method == "thread/start":
            result = {"thread": {"id": "chat", "name": "Named", "cwd": "/tmp"}}
        elif method == "turn/start":
            inputs.append(params["input"])
            turn = {"id": str(len(inputs)), "status": "completed", "items": []}
            result = {"turn": turn}
            send({"method": "turn/completed", "params": {"threadId": params["threadId"], "turn": turn}})
        elif method == "fixture/inputs":
            result = {"inputs": inputs}
        send({"id": message["id"], "result": result})
    """#

    private func directory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func model(_ id: String, name: String? = nil, efforts: [String] = ["low", "medium", "high"]) throws -> ModelChoice {
        try XCTUnwrap(ModelChoice(["model": id, "displayName": name ?? id,
                                   "supportedReasoningEfforts": efforts.map { ["reasoningEffort": $0] }]))
    }

    private func send(_ text: String, in store: DesktopStore) async throws {
        store.draft = text
        store.send()
        let deadline = ContinuousClock.now + .seconds(10)
        while store.sending || store.busy {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testDefaultsPersistAndRejectImpossibleAllocations() throws {
        let prefs = DesktopPreferences(directory: directory())
        let plan = AgentPlan(mode: .selected, rows: [.init(harness: .claude, model: "opus", effort: "high", count: 2)], required: false)
        prefs.chatDefaults.agents = plan
        // Rows keep their identity, so reading the preferences again is not a change.
        XCTAssertEqual(DesktopPreferences(directory: prefs.directory).chatDefaults.agents, plan)
        prefs.chatDefaults.agents = AgentPlan(mode: .disabled)
        XCTAssertEqual(DesktopPreferences(directory: prefs.directory).chatDefaults.agents.mode, .disabled)

        for count in [-1, 0, AgentPlan.limit + 1, Int.max] {
            let bad = AgentPlan(mode: .selected, rows: [.init(harness: .claude, model: "opus", effort: "high", count: count)])
            XCTAssertEqual(AgentPlan.stored(bad.encoded), AgentPlan())
        }
        XCTAssertEqual(AgentPlan.stored(AgentPlan(mode: .selected).encoded), AgentPlan())
        XCTAssertEqual(AgentPlan.stored("{}"), AgentPlan())
    }

    func testMessagesFollowTheDefaultsUntilOneIsChanged() throws {
        let store = DesktopStore()
        let first = AgentPlan(mode: .selected, rows: [.init(harness: .codex, model: "luna", effort: "low")], required: false)
        store.updateChatDefaults({ var defaults = ChatDefaults(); defaults.agents = first; return defaults }())
        XCTAssertEqual(store.agentPlan, first)

        // Turning them off for one message leaves the defaults, and other chats, alone.
        store.agentPlan = AgentPlan()
        let draft = WorkspaceLocation(store)
        store.newChat()
        XCTAssertEqual(store.agentPlan, first)
        draft.open(in: store)
        XCTAssertEqual(store.agentPlan, AgentPlan())

        let chat = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        store.threadStates[chat.id] = ThreadViewState()
        store.threadStates[chat.id]?.resumed = true
        store.open(chat)
        store.chatDefaults.agents = AgentPlan(mode: .disabled)
        XCTAssertEqual(store.agentPlan.mode, .disabled, "An open chat follows the new defaults.")
    }

    func testUnusableDefaultsDoNotHoldBackAMessage() async throws {
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", Self.runtime])
        }
        defer { store.shutdown() }
        store.harness = .claude
        store.cwd = "/tmp"
        store.chatDefaults.agents = AgentPlan(mode: .selected, rows: [.init(harness: .codex, model: "retired", effort: "low")])

        try await send("Hello", in: store)
        XCTAssertEqual(store.draft, "")
        XCTAssertTrue(store.notice?.hasPrefix("Default subagent settings weren’t applied. ") == true, store.notice ?? "No notice")
        XCTAssertTrue(store.agentRuns.isEmpty)

        // A slash command has to arrive alone, so it skips the defaults without a warning.
        try await send("/compact", in: store)
        XCTAssertNil(store.notice)
        let peer = try await store.connect(.claude)
        let reply = try await peer.request("fixture/inputs")
        let inputs = try XCTUnwrap(reply["inputs"] as? [[JSONObject]])
        XCTAssertEqual(inputs.map { $0.compactMap { $0["text"] as? String } }, [["Hello"], ["/compact"]])

        // The same problem in a selection made for this message returns it to the composer.
        store.agentPlan = store.chatDefaults.agents
        try await send("Again", in: store)
        XCTAssertEqual(store.draft, "Again")
        XCTAssertNotNil(store.chosenAgents)

        // Opting out for one message lasts for that message.
        store.agentPlan = AgentPlan()
        try await send("Again", in: store)
        XCTAssertNil(store.notice)
        XCTAssertNil(store.chosenAgents)
    }

    func testCommandsAreRecognizedOnlyWhereTheHarnessRunsThem() {
        for (text, command) in [("/compact", true), ("/review the diff", true), ("/plugin:skill", true), ("/tmp/file is broken", false),
                                ("/", false), ("Run /compact", false), ("", false)] {
            let input = ComposerInput(blocks: DesktopStore.turnInput(text, attachments: []))
            XCTAssertEqual(input.runsCommand(on: .claude), command, text)
            XCTAssertFalse(input.runsCommand(on: .codex), text)
        }
    }

    func testOrchestratorsCannotBeSubagents() throws {
        let store = DesktopStore()
        store.catalog[.antigravity] = [try model("gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)", efforts: [])]
        let plan = AgentPlan(mode: .selected, rows: [.init(harness: .antigravity, model: "gemini-pro-orchestrator-neon", effort: "")])
        XCTAssertThrowsError(try plan.resolve(store.catalog, parent: store.composerChoices))
    }

    func testTranscriptHidesTheAllocation() throws {
        let store = DesktopStore()
        store.catalog[.codex] = [try model("luna")]
        var plan = AgentPlan(mode: .selected, rows: [.init(harness: .codex, model: "luna", effort: "low")])
        for policy in ["Use all", "As needed", "Off"] {
            plan.required = policy == "Use all"
            if policy == "Off" { plan = AgentPlan(mode: .disabled) }
            XCTAssertEqual(plan.policy, policy)
            let run = try AgentRun(store: store, plan: plan, choices: store.composerChoices, directory: "/", roots: [], original: "")
            let input = ComposerInput(blocks: DesktopStore.turnInput("Hello", attachments: [])).withAllocation(run.instruction)
            XCTAssertEqual(input.blocks.count, 2)
            XCTAssertEqual(ChatMessage.outgoing(id: "request", input: input.blocks)?.text, "Hello", policy)
        }
    }

    func testRunStaysOpenUntilItsChatIsNamed() throws {
        let store = DesktopStore()
        store.catalog[.codex] = [try model("luna")]
        let plan = AgentPlan(mode: .selected, rows: [.init(harness: .codex, model: "luna", effort: "low")], required: false)
        let chat = try XCTUnwrap(DesktopSession(["id": "parent", "cwd": "/"], harness: .codex))
        let state = ThreadViewState()
        store.threadStates[chat.id] = state
        let history = directory()
        let run = try AgentRun(store: store, plan: plan, choices: store.composerChoices, directory: "/", roots: [], original: "")
        run.peers["parent"] = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        run.attach(chat)
        state.generatingTitle = true
        run.advance()
        XCTAssertTrue(run.awaitingTitle)
        XCTAssertFalse(run.closed)
        state.generatingTitle = false
        run.advance()
        XCTAssertTrue(run.closed)
        XCTAssertNil(store.agentRuns[chat.id])

        // Nothing was assigned, so there is no history to keep.
        let saved = AgentHistory(directory: history)
        saved.save(run.record) { XCTFail($0) }
        saved.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
    }

    func testSettingsPicker() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        store.catalog = [.codex: [try model("gpt-6-luna", name: "GPT-6 Luna")], .claude: [try model("haiku", name: "Haiku 5.5")],
                         .antigravity: [try model("gemini-pro-orchestrator", name: "Orchestrator (Carbon)", efforts: []),
                                        try model("gemini-4-hydrogen", name: "Gemini Hydrogen")]]
        let prefs = DesktopPreferences(directory: directory())
        let size = CGSize(width: 720, height: 820)
        let view = SettingsDetail(page: .configuration).frame(width: size.width, height: size.height).popupHost()
            .font(DesktopFont.font(size: 13))
            .environment(store).environment(DesktopNavigation()).environment(prefs).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -12000, y: 0), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let folder = ProcessInfo.processInfo.environment["AZEL_AGENT_SNAPSHOTS"] else { return }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        try await settle("settings")
        try clickTestWindow(window, at: CGPoint(x: 645, y: 442))
        try await settle("settings-open")
        try clickTestWindow(window, at: CGPoint(x: 667, y: 363)) // Add Codex
        try await settle("settings-added")
        let agents = prefs.chatDefaults.agents
        XCTAssertEqual(agents.rows.map(\.model), ["gpt-6-luna"])
        XCTAssertEqual(agents.policy, "As needed", "A default covers small messages too, so its agents start out optional.")
        XCTAssertNil(store.chosenAgents)
        try clickTestWindow(window, at: CGPoint(x: 440, y: 281)) // Antigravity's models
        try await settle("settings-models")
    }
}
