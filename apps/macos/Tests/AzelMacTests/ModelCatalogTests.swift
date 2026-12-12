import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class ModelCatalogTests: XCTestCase {
    private static let responder = #"""
    import json, sys
    for line in sys.stdin:
        packet = json.loads(line)
        page = packet["params"].get("cursor")
        if not page:
            models = [{"id":"a","displayName":"Model-1","isDefault":True},
                      {"model":"a","displayName":"Repeated"},
                      {"id":"default"}, {"model":"recommended"}, {"id":"hidden","hidden":True}]
            next_page = "page-two"
        elif page == "page-two":
            models = [{"id":"a"}, {"id":"b","displayName":"Model-10"}]
            next_page = "page-three"
        else:
            models = [{"id":"saved","displayName":"Model-3","supportedReasoningEfforts":[{"reasoningEffort":"high"}]}]
            next_page = "page-two"
        print(json.dumps({"id":packet["id"],"result":{"data":models,"nextCursor":next_page}}), flush=True)
    """#

    func testSavedModelOnLaterPageSurvivesDuplicatesAndRepeatedCursors() async throws {
        let store = DesktopStore()
        let peer = RuntimePeer(harness: store.harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", Self.responder])
        try peer.launch()
        defer { peer.shutdown() }
        store.model = "saved"
        store.effort = "high"
        try await store.fetchModels(peer, version: store.refreshVersion)
        XCTAssertEqual(store.models.map(\.id), ["b", "saved", "a"])
        XCTAssertEqual(store.models.last?.name, "Model-1")
        XCTAssertEqual(store.model, "saved")
        XCTAssertEqual(store.effort, "high")
    }

    func testSortingAProviderCatalog() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let families = ["Opus", "Sonnet", "Haiku", "Fable"]
        for count in [10, 100, 800] {
            let data: [JSONObject] = (0..<count).map { i in
                let family = families[i % families.count]
                let version = "\((i * 5) % 7).\((i * 29) % 83)"
                return ["model": "local-\(i)", "displayName": "\(family) \(version)"]
            }
            let start = ContinuousClock.now
            for _ in 0..<10 {
                let models = data.compactMap(ModelChoice.init).sorted(by: ModelChoice.pickerOrder)
                XCTAssertEqual(models.count, count)
            }
            print("PERF parse and sort \(count) models in \((ContinuousClock.now - start) / 10)")
        }
    }
}
