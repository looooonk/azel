import XCTest
@testable import AzelMac

final class ComposerChoicesTests: XCTestCase {
    @MainActor func testNewClaudeChatUsesOpusAtExtraHighAndModelsSortNumerically() throws {
        func choice(_ id: String, _ name: String, defaultModel: Bool = false) throws -> ModelChoice {
            try XCTUnwrap(ModelChoice(["model": id, "displayName": name, "isDefault": defaultModel,
                                       "supportedReasoningEfforts": ["medium", "xhigh"].map { ["reasoningEffort": $0] },
                                       "defaultReasoningEffort": defaultModel ? "xhigh" : "medium"]))
        }
        let claude = try [choice("fable", "Fable 5.2"), choice("future", "Haiku 5.10"),
                          choice("sonnet", "Sonnet 5.5"), choice("opus", "Opus 5.5", defaultModel: true),
                          choice("mythos", "Mythos 5.2")].sorted(by: ModelChoice.pickerOrder)
        let codex = try [choice("sol", "GPT-6.2-Sol"), choice("terra", "GPT-6.1-Terra"),
                         choice("astra", "GPT-6.2-Astra")].sorted(by: ModelChoice.pickerOrder)
        XCTAssertEqual(claude.map(\.id), ["future", "opus", "sonnet", "mythos", "fable"])
        XCTAssertEqual(codex.map(\.name), ["GPT-6.2 Astra", "GPT-6.2 Sol", "GPT-6.1 Terra"])
        let store = DesktopStore()
        store.catalog = [.claude: claude, .codex: codex]
        store.chatDefaults.harness = .claude
        store.effort = "medium"
        store.setHarness(.claude)
        XCTAssertEqual(store.model, "opus")
        XCTAssertEqual(store.effort, "xhigh")
        store.chooseModel("sonnet")
        store.effort = "medium"
        store.permission = "Full Access"
        store.newChat()
        XCTAssertEqual(store.model, "opus")
        XCTAssertEqual(store.effort, "xhigh")
        XCTAssertEqual(store.permission, "Ask for approval")
    }

    func testExpandingPickerPreservesRightEdgeAndFitsInSmallWindow() {
        let window = CGSize(width: 720, height: 480)
        for anchorWidth in [65.0, 128.0, 188.0] {
            let anchor = CGRect(x: 660 - anchorWidth, y: 429, width: anchorWidth, height: 25)
            let placement = PopupPlacement(anchor: anchor, edge: .above, trailing: true)
            for height in [90.0, 362.0] {
                let panel = CGSize(width: 248, height: height)
                let frame = CGRect(origin: placement.origin(panel: panel, window: window), size: panel)
                XCTAssertEqual(frame.maxX, anchor.maxX)
                XCTAssertLessThan(frame.maxY, anchor.minY)
                XCTAssertTrue(CGRect(origin: .zero, size: window).contains(frame))
            }
        }
    }
}
