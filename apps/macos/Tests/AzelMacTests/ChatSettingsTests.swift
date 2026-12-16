import Foundation
import XCTest
@testable import AzelMac

/// A chat reopened after a relaunch keeps the settings its latest turn ran with.
@MainActor
final class ChatSettingsTests: XCTestCase {
    /// Answers like a runtime that reports no permissions for a stored chat it hasn't resumed.
    /// Only `/tmp` has a folder permission configuration.
    private static let fixture = #"""
    import json, sys
    harness = sys.argv[1]
    waiting = False
    pending = []
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        method, params, result = message.get("method"), message.get("params", {}), {}
        if method == "test/continue":
            waiting = False
            for reply in pending:
                print(json.dumps(reply), flush=True)
            pending.clear()
        elif method == "thread/start":
            result = {"thread": {"id": "new", "cwd": params["cwd"]}}
        elif method == "turn/start":
            result = {"turn": {"id": "running"}}
        elif method == "thread/read":
            result = {"thread": {"id": params["threadId"], "cwd": "/tmp", "turns": [], "model": "runtime-model"},
                      "effort": "low"}
            if params["threadId"] == "slow-settings":
                waiting = True
                answer = {"type": "agentMessage", "id": "answer", "text": "Ready to read"}
                result["thread"]["turns"] = [{"id": "t", "status": "completed", "items": [answer]}]
            if harness == "claude":
                result["permissionMode"] = "default"
        elif method == "config/read" and params["cwd"] == "/tmp":
            result = {"config": {"sandbox_mode": "read-only", "approval_policy": "never"}, "layers": []}
        reply = {"id": message["id"], "result": result}
        if waiting and method != "thread/read":
            pending.append(reply)
        else:
            print(json.dumps(reply), flush=True)
    """#

    private func settingsFile() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("chat-settings.json")
    }

    private func launch(_ file: URL) throws -> DesktopStore {
        let store = DesktopStore(makePeer: { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.fixture, source.rawValue])
        }, chatSettings: ChatSettingsStore(file: file))
        addTeardownBlock { @MainActor in store.shutdown() }
        let model = try XCTUnwrap(ModelChoice(["model": "sol", "displayName": "Sol", "serviceTiers": [["id": "fast"]],
                                               "supportedReasoningEfforts": ["low", "high"].map { ["reasoningEffort": $0] },
                                               "defaultReasoningEffort": "low"]))
        let runtime = try XCTUnwrap(ModelChoice(["model": "runtime-model", "displayName": "Runtime", "isDefault": true,
                                                 "supportedReasoningEfforts": [["reasoningEffort": "low"]]]))
        store.catalog = [.codex: [runtime, model], .claude: [runtime, model]]
        return store
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out waiting for the store.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func open(_ id: String, on harness: Harness, cwd: String = "/tmp", in store: DesktopStore) async throws {
        let chat = try XCTUnwrap(DesktopSession(["id": id, "cwd": cwd], harness: harness))
        store.sessionIndex[chat.id] = chat
        store.open(chat)
        try await waitUntil { !store.loading }
    }

    func testSentSettingsOutliveARelaunchOnEitherHarness() async throws {
        for harness in [Harness.codex, .claude] {
            let file = settingsFile()
            let first = try launch(file)
            first.setHarness(harness)
            first.applyCatalog()
            first.cwd = "/tmp"
            first.chooseModel("sol")
            first.effort = "high"
            first.fastMode = true
            first.permission = "Full Access"
            first.planMode = true
            first.draft = "hello"
            first.send()
            try await waitUntil { !first.sending }
            XCTAssertNil(first.notice)
            XCTAssertEqual(first.selected?.threadID, "new")

            // The runtime reports other settings, and no permissions, for the stored chat.
            let relaunched = try launch(file)
            try await open("new", on: harness, in: relaunched)
            XCTAssertEqual([relaunched.model, relaunched.effort, relaunched.permission], ["sol", "high", "Full Access"], "\(harness)")
            XCTAssertTrue(relaunched.fastMode)
            XCTAssertTrue(relaunched.planMode)
            XCTAssertEqual(relaunched.composerChoices.turnParameters(roots: [])["model"] as? String, "sol")

            // A chat this app never sent a turn in shows what the runtime reports.
            try await open("other", on: harness, in: relaunched)
            XCTAssertEqual([relaunched.model, relaunched.effort, relaunched.permission], ["runtime-model", "low", "Ask for approval"])
            XCTAssertFalse(relaunched.planMode)
        }
    }

    func testRestoredFolderPermissionsAreReadAgain() async throws {
        let file = settingsFile()
        let saved = ChatSettingsStore(file: file)
        let configured = ComposerChoices(harness: .codex, permission: ConfiguredPermissions.title, model: "sol",
                                         effort: "high", fastTier: nil)
        for id in ["codex/configured", "codex/moved"] { try await saved.save(ChatSettings(configured), for: id) }

        let store = try launch(file)
        try await open("configured", on: .codex, in: store)
        XCTAssertEqual(store.permission, ConfiguredPermissions.title)
        XCTAssertEqual(store.composerChoices.threadParameters["sandbox"] as? String, "read-only")

        // The folder no longer configures permissions, so the chat asks for approval.
        try await open("moved", on: .codex, cwd: "/", in: store)
        XCTAssertEqual(store.permission, "Ask for approval")
        XCTAssertNil(store.selectedPermissions)
    }

    func testHistoryIsReadableWhileFolderSettingsArePending() async throws {
        let file = settingsFile()
        let saved = ChatSettingsStore(file: file)
        let configured = ComposerChoices(harness: .codex, permission: ConfiguredPermissions.title, model: "sol",
                                         effort: "high", fastTier: nil)
        let chat = try XCTUnwrap(DesktopSession(["id": "slow-settings", "cwd": "/tmp"], harness: .codex))
        try await saved.save(ChatSettings(configured), for: chat.id)

        let store = try launch(file)
        store.sessionIndex[chat.id] = chat
        store.open(chat)
        try await waitUntil { store.threadStates[chat.id]?.items.first?.text == "Ready to read" }
        XCTAssertEqual(store.messages.first?.text, "Ready to read")
        XCTAssertTrue(store.loading)
        store.draft = "Wait for settings"
        store.send()
        XCTAssertEqual(store.draft, "Wait for settings")

        let peer = try XCTUnwrap(store.peers[.codex])
        _ = try await peer.request("test/continue")
        try await waitUntil { !store.loading }
        XCTAssertEqual(store.composerChoices.threadParameters["sandbox"] as? String, "read-only")
    }

    func testRestoringPermissionsUsesModesTheHarnessSupports() {
        let state = ThreadViewState()
        let fullAccess = ChatSettings(ComposerChoices(harness: .claude, permission: "Full Access", model: "",
                                                      effort: "", fastTier: nil))
        fullAccess.apply(to: state, harness: .antigravity)
        XCTAssertEqual(state.permission, "Full Access")
        let configured = ChatSettings(ComposerChoices(harness: .codex, permission: ConfiguredPermissions.title,
                                                      model: "", effort: "", fastTier: nil))
        configured.apply(to: state, harness: .claude)
        XCTAssertEqual(state.permission, "Ask for approval")
    }

    func testADamagedFileIsReportedAndReplacedAtTheNextSave() async throws {
        let file = settingsFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)
        let damaged = ChatSettingsStore(file: file)
        let error = await damaged.load()
        XCTAssertNotNil(error)
        let settings = ChatSettings(ComposerChoices(harness: .codex, permission: "Full Access", model: "sol",
                                                    effort: "high", fastTier: "fast", planMode: true))
        try await damaged.save(settings, for: "codex/one")

        let reloaded = ChatSettingsStore(file: file)
        let reloadedError = await reloaded.load()
        let value = await reloaded.settings(for: "codex/one")
        let missingError = await ChatSettingsStore(file: settingsFile()).load()
        XCTAssertNil(reloadedError)
        XCTAssertEqual(value, settings)
        XCTAssertNil(missingError, "A missing file is not an error.")
    }

    func testFailedSaveCanBeRetriedWithTheSameSettings() async throws {
        let file = settingsFile()
        let parent = file.deletingLastPathComponent()
        try Data("blocked".utf8).write(to: parent)
        let saved = ChatSettingsStore(file: file)
        let settings = ChatSettings(ComposerChoices(harness: .codex, permission: "Read only", model: "sol",
                                                    effort: "high", fastTier: nil))
        do {
            try await saved.save(settings, for: "codex/one")
            XCTFail("Saving inside a regular file should fail.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("save")) }
        try FileManager.default.removeItem(at: parent)
        try await saved.save(settings, for: "codex/one")
        let restored = await ChatSettingsStore(file: file).settings(for: "codex/one")
        XCTAssertEqual(restored, settings)
    }

    func testInterruptedFirstLookupStillRestoresOnlyTheMatchingChat() async throws {
        let file = settingsFile()
        let saved = ChatSettingsStore(file: file)
        let settings = ChatSettings(ComposerChoices(harness: .codex, permission: "Read only", model: "sol",
                                                    effort: "high", fastTier: "fast", planMode: true))
        try await saved.save(settings, for: "codex/first")
        let store = try launch(file)
        for id in ["first", "second"] {
            store.open(try XCTUnwrap(DesktopSession(["id": id, "cwd": "/tmp"], harness: .codex)))
        }
        try await waitUntil { !store.loading }
        XCTAssertEqual(store.selected?.threadID, "second")
        XCTAssertEqual(store.permission, "Ask for approval")
        XCTAssertFalse(store.planMode)
        try await open("first", on: .codex, in: store)
        XCTAssertEqual(store.permission, "Read only")
        XCTAssertEqual(store.model, "sol")
        XCTAssertTrue(store.planMode)
        XCTAssertTrue(store.fastMode)
    }

    func testUsingTheDefaultModelStillRestoresSavedPermissions() async throws {
        let file = settingsFile()
        let saved = ChatSettingsStore(file: file)
        let settings = ChatSettings(ComposerChoices(harness: .claude, permission: "Accept edits", model: "",
                                                    effort: "", fastTier: nil, planMode: true))
        try await saved.save(settings, for: "claude/first")
        let store = try launch(file)
        try await open("first", on: .claude, in: store)
        XCTAssertEqual(store.permission, "Accept edits")
        XCTAssertTrue(store.planMode)
    }
}
