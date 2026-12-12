import XCTest
@testable import AzelMac

@MainActor
final class ChatDefaultsTests: XCTestCase {
    private func model(_ id: String, recommended: Bool = false, fast: Bool = false) throws -> ModelChoice {
        try XCTUnwrap(ModelChoice(["model": id, "displayName": id, "isDefault": recommended,
                                   "supportedReasoningEfforts": ["low", "medium", "high"].map { ["reasoningEffort": $0] },
                                   "defaultReasoningEffort": "medium",
                                   "serviceTiers": fast ? [["id": "fast"]] : []]))
    }

    private func preferences() -> DesktopPreferences {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return DesktopPreferences(directory: directory)
    }

    func testDefaultsPersistAndIgnoreModesTheirHarnessLacks() {
        let prefs = preferences()
        XCTAssertEqual(prefs.chatDefaults, ChatDefaults())
        var defaults = ChatDefaults()
        defaults.automaticTitles = false
        defaults.harness = .claude
        defaults[.claude] = HarnessDefaults(model: "sonnet", effort: "high", fastMode: true, permission: "Accept edits")
        defaults[.codex].permission = "Read only"
        prefs.chatDefaults = defaults
        XCTAssertEqual(DesktopPreferences(directory: prefs.directory).chatDefaults, defaults)

        // Codex has no Accept edits mode, so a stale or hand-edited value falls back to asking.
        defaults[.codex].permission = "Accept edits"
        prefs.chatDefaults = defaults
        XCTAssertEqual(DesktopPreferences(directory: prefs.directory).chatDefaults[.codex].permission, "Ask for approval")

        prefs.chatDefaults = ChatDefaults()
        let stored = try? String(contentsOf: prefs.directory.appendingPathComponent("preferences.json"), encoding: .utf8)
        XCTAssertFalse(stored?.contains("newChat") ?? true, "Unchanged defaults stay out of the file.")
    }

    func testNewChatsStartFromTheDefaultsOfTheirHarness() throws {
        let store = DesktopStore()
        store.catalog = [.codex: [try model("luna", recommended: true), try model("sol", fast: true)],
                         .claude: [try model("opus", recommended: true), try model("haiku", fast: true)]]
        var defaults = ChatDefaults()
        defaults.harness = .claude
        defaults[.claude] = HarnessDefaults(model: "haiku", effort: "low", fastMode: true, permission: "Accept edits")
        defaults[.codex].permission = "Full Access"

        // The open new chat takes the new defaults.
        store.updateChatDefaults(defaults)
        XCTAssertEqual(store.harness, .claude)
        XCTAssertEqual([store.model, store.effort, store.permission], ["haiku", "low", "Accept edits"])
        XCTAssertTrue(store.fastMode)

        // Switching harness in a new chat starts from that harness's defaults.
        store.setHarness(.codex)
        XCTAssertEqual([store.model, store.effort, store.permission], ["luna", "medium", "Full Access"])
        XCTAssertFalse(store.fastMode)

        // Editing the defaults of the other harness leaves this draft's choices alone.
        store.chooseModel("sol")
        defaults[.claude].effort = "high"
        store.updateChatDefaults(defaults)
        XCTAssertEqual(store.model, "sol")

        store.newChat()
        XCTAssertEqual(store.harness, .claude)
        XCTAssertEqual([store.model, store.effort, store.permission], ["haiku", "high", "Accept edits"])

        // A model that is no longer offered falls back to the recommended one and its default effort.
        defaults[.claude] = HarnessDefaults(model: "retired", effort: "high")
        store.updateChatDefaults(defaults)
        XCTAssertEqual([store.model, store.effort], ["opus", "high"])
    }

    func testOpenChatKeepsItsSettingsWhenDefaultsChange() throws {
        let store = DesktopStore()
        store.catalog = [.codex: [try model("luna", recommended: true)], .claude: [try model("opus", recommended: true)]]
        let chat = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        store.threadStates[chat.id] = ThreadViewState()
        store.threadStates[chat.id]?.resumed = true
        store.open(chat)
        store.permission = "Read only"
        var defaults = ChatDefaults()
        defaults.harness = .claude
        store.updateChatDefaults(defaults)
        XCTAssertEqual(store.harness, .codex)
        XCTAssertEqual(store.permission, "Read only")
        store.newChat()
        XCTAssertEqual(store.harness, .claude)
        XCTAssertEqual(store.model, "opus")
    }
}
