import Foundation
import XCTest
@testable import AzelMac

/// The store state that decides when the sidebar and composer draw skeletons.
@MainActor
final class LoadingStateTests: XCTestCase {
    /// Answers every request; Claude's chat list arrives well after Codex's.
    private static let fixture = #"""
    import json, sys, time
    harness = sys.argv[1]
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        method, result = message.get("method"), {}
        if method == "thread/list":
            if harness == "claude":
                time.sleep(1.5)
            result = {"data": [{"id": harness + "-chat", "name": harness + " chat", "updatedAt": 10}], "nextCursor": None}
        elif method == "project/list":
            result = {"data": []}
        elif method == "model/list":
            result = {"data": [{"id": harness + "-model", "displayName": harness + " model", "isDefault": True}]}
        print(json.dumps({"id": message["id"], "result": result}), flush=True)
    """#

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out waiting for the store.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testEachSidebarListStaysPendingUntilItsFirstReadArrives() async throws {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.fixture, source.rawValue])
        }
        defer { store.shutdown() }
        XCTAssertTrue(store.modelPending)
        store.start()
        XCTAssertEqual(store.pendingLists, [.chats(.codex), .chats(.claude), .chats(.antigravity), .projects])

        try await waitUntil {
            !store.pendingLists.contains(.chats(.codex)) && !store.pendingLists.contains(.chats(.antigravity))
        }
        XCTAssertTrue(store.pendingLists.contains(.chats(.claude)))
        XCTAssertEqual(Set(store.sessions.map(\.title)), ["codex chat", "antigravity chat"])

        try await waitUntil { store.pendingLists.isEmpty }
        XCTAssertEqual(Set(store.sessions.map(\.title)), ["codex chat", "claude chat", "antigravity chat"])
        XCTAssertEqual(store.models.map(\.id), ["codex-model"])
        XCTAssertFalse(store.modelPending)

        // A refresh keeps the loaded lists on screen instead of returning to skeletons.
        store.refresh()
        XCTAssertTrue(store.pendingLists.isEmpty)
    }

    func testFailedReadsStopShowingTheirListsAndModelsAsLoading() async throws {
        let store = DesktopStore { source in RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: []) }
        defer { store.shutdown() }
        store.start()
        try await waitUntil { store.pendingLists.isEmpty }
        XCTAssertEqual(store.catalogFailures, [.codex, .claude, .antigravity])
        XCTAssertFalse(store.modelPending)

        // Switching harness retries its catalog, which shows as loading until that attempt fails too.
        store.setHarness(.claude)
        XCTAssertTrue(store.modelPending)
        try await waitUntil { store.catalogFailures.contains(.claude) }
        XCTAssertFalse(store.modelPending)
    }

    func testOpeningAChatHidesTheDefaultModelUntilItsSavedSettingsArrive() throws {
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        let state = ThreadViewState()
        store.models = [try XCTUnwrap(ModelChoice(["id": "default-model", "isDefault": true]))]
        store.selected = chat
        store.threadStates[chat.id] = state
        store.loading = true
        XCTAssertTrue(store.modelPending)
        state.model = "saved-model"
        XCTAssertFalse(store.modelPending)
        state.model = ""
        store.loading = false
        XCTAssertFalse(store.modelPending)
    }
}
