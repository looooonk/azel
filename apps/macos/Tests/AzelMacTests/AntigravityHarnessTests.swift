import Foundation
import SwiftUI
import XCTest
@testable import AzelMac

/// Antigravity runs in its own desktop server with the bridged harness protocol.
@MainActor
final class AntigravityHarnessTests: XCTestCase {
    func testAntigravityPermissionChoices() {
        XCTAssertEqual(Harness.antigravity.title, "Antigravity")
        XCTAssertEqual(Harness.antigravity.permissionModes, ["Ask for approval", "Accept edits", "Approve for me", "Full Access"])
        XCTAssertTrue(Harness.antigravity.bridged)
        XCTAssertEqual(Harness(rawValue: "antigravity"), .antigravity)
    }

    func testChoicesUseTheBridgedNamesWithoutFastMode() {
        let choices = ComposerChoices(harness: .antigravity, permission: "Accept edits", model: "gemini-4-hydrogen",
                                      effort: "medium", fastTier: nil)
        let expected: NSDictionary = ["model": "gemini-4-hydrogen", "effort": "medium", "permissionMode": "acceptEdits"]
        XCTAssertEqual(choices.threadParameters as NSDictionary, expected)
        XCTAssertEqual(choices.turnParameters(roots: ["/extra"]) as NSDictionary, expected)

        var full = ComposerChoices(harness: .antigravity, permission: "Full Access", model: "", effort: "",
                                   fastTier: nil)
        XCTAssertEqual(full.threadParameters as NSDictionary, ["permissionMode": "bypassPermissions"])
        XCTAssertEqual(full.turnParameters(roots: []) as NSDictionary, ["permissionMode": "bypassPermissions"])
        full.planMode = true
        XCTAssertEqual(full.turnParameters(roots: []) as NSDictionary, ["permissionMode": "plan"])

        let planning = ComposerChoices(harness: .antigravity, permission: "Approve for me", model: "", effort: "",
                                       fastTier: nil, planMode: true)
        XCTAssertEqual(planning.threadParameters as NSDictionary, ["permissionMode": "plan"])
    }

    /// Answers like `azel-desktop-server antigravity` for one stored conversation.
    private static let fixture = #"""
    import json, sys
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        method, result = message.get("method"), {}
        if method == "thread/read":
            result = {"thread": {"id": "ag-1", "cwd": "/tmp", "turns": []},
                      "model": "gemini-4-hydrogen", "effort": "medium", "permissionMode": "acceptEdits"}
        elif method == "model/list":
            result = {"data": [{"id": "gemini-4-hydrogen", "displayName": "Gemini 4 Hydrogen",
                                "supportedReasoningEfforts": [{"reasoningEffort": "low"}, {"reasoningEffort": "medium"}],
                                "defaultReasoningEffort": "low"},
                               {"id": "gemini-4-neon", "displayName": "Gemini 4 Neon", "isDefault": True,
                                "supportedReasoningEfforts": [{"reasoningEffort": "high"}],
                                "defaultReasoningEffort": "high"}]}
        print(json.dumps({"id": message["id"], "result": result}), flush=True)
    """#

    func testReopeningAConversationShowsTheSettingsAntigravityAccepted() async throws {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.fixture])
        }
        defer { store.shutdown() }
        let chat = try XCTUnwrap(DesktopSession(["id": "ag-1", "cwd": "/tmp"], harness: .antigravity))
        store.sessionIndex[chat.id] = chat
        store.open(chat)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while store.loading {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out opening the chat.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.harness, .antigravity)
        XCTAssertEqual(store.model, "gemini-4-hydrogen")
        XCTAssertEqual(store.effort, "medium")
        XCTAssertEqual(store.permission, "Accept edits")
        XCTAssertFalse(store.planMode)
    }
}

extension FilePreviewTests {
    func testGeminiHeliumPickerKeepsTheAntigravityIDAndThinkingLevels() async throws {
        let store = DesktopStore()
        store.harness = .antigravity
        let levels = ["low", "medium", "high", "xhigh"]
        let helium = try XCTUnwrap(ModelChoice([
            "model": "gemini-helium", "displayName": "Gemini Helium",
            "supportedReasoningEfforts": levels.map { ["reasoningEffort": $0] },
            "defaultReasoningEffort": "medium"
        ]))
        store.models = [helium]
        let view = ModelPopover().environment(store).environment(DesktopPreferences(directory: try directory()))
        let window = window(view, size: CGSize(width: 248, height: 345), acceptsKeys: true, backingScale: 2)
        defer { window.orderOut(nil) }
        try click(await renderedCenter("Gemini 4 Helium", in: window, snapshot: "helium-picker"), in: window)
        try await settle(window)
        XCTAssertEqual(store.model, "gemini-helium")
        XCTAssertEqual(helium.efforts, levels)
        XCTAssertEqual(store.effort, "medium")
        XCTAssertEqual(store.composerChoices.turnParameters(roots: [])["model"] as? String, "gemini-helium")
        XCTAssertEqual(ModelChoice.historyName("gemini-helium-xhigh"), helium.name)
        XCTAssertEqual(ModelChoice.historyName("Gemini Helium (High)"), helium.name)
    }
}
