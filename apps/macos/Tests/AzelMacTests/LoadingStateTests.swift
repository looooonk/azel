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

extension LoadingStateTests {
    /// Hold a list reply until the test releases it, without blocking other requests.
    private static let independentLists = #"""
    import json, sys
    source = sys.argv[1]
    counts = {}
    first = None
    delayed = None
    def send(i, **fields):
        print(json.dumps({"id": i, **fields}), flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        i, method = message["id"], message["method"]
        counts[method] = counts.get(method, 0) + 1
        if method != "initialize" and first is None:
            first = method
        if method == "model/list":
            send(i, result={"data": [{"id": source + "-model", "isDefault": True}]})
        elif method == "thread/list" and source == "claude":
            delayed = i
        elif method == "thread/list" and source == "codex" and "searchTerm" in message["params"]:
            params = message["params"]
            chat = {"id": "archived" if params.get("archived") else "active", "name": "Title", "preview": params["searchTerm"]}
            send(i, result={"data": [chat, chat]})
        elif method == "project/list":
            send(i, error={"message": "project store unavailable"})
        elif method == "release" and delayed is not None:
            send(delayed, result={"data": [{"id": "late"}]})
            send(i, result={})
        elif method == "inspect":
            send(i, result={"first": first, "models": counts.get("model/list", 0), "reads": counts.get("thread/read", 0)})
        else:
            send(i, result={})
    """#

    private func makeStore() -> DesktopStore {
        DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.independentLists, source.rawValue])
        }
    }

    func testSearchDeliversCurrentChatsBeforeSlowIndexesAndCancelsSupersededReads() async throws {
        let store = makeStore()
        defer { store.shutdown() }
        let peer = try await store.connect(.claude)
        for archived in [true, false] {
            var received = [DesktopSession]()
            var complete = false
            let search = Task {
                await store.searchSessions(archived ? "" : "needle", archived: archived) { received += $0 }
                complete = true
            }
            try await waitUntil { !received.isEmpty }
            XCTAssertFalse(complete)
            XCTAssertEqual(received.map(\.id), [archived ? "codex/archived" : "codex/active"])
            if !archived {
                search.cancel()
                try await waitUntil { complete }
            }
            _ = try await peer.request("release")
            await search.value
            XCTAssertEqual(received.map(\.id), archived ? ["codex/archived", "claude/late"] : ["codex/active"])
        }
    }

    func testFailureOfProjectsLeavesPendingChatsAndAvailableModelsAlone() async throws {
        let store = makeStore()
        defer { store.shutdown() }
        store.setHarness(.claude)
        store.start()
        try await waitUntil { !store.pendingLists.contains(.projects) && !store.modelPending }
        XCTAssertTrue(store.pendingLists.contains(.chats(.claude)))
        XCTAssertTrue(store.notice?.contains("project store unavailable") == true)
        let peer = try XCTUnwrap(store.peers[.claude])
        let status = try await peer.request("inspect")
        XCTAssertEqual(status["first"] as? String, "model/list")
        XCTAssertEqual(store.model, "claude-model")
        XCTAssertFalse(store.catalogFailures.contains(.claude))
        _ = try await peer.request("release")
        try await waitUntil { store.pendingLists.isEmpty }
        XCTAssertEqual(store.sessions.map(\.threadID), ["late"])
    }

    func testChangingHarnessDuringStartupSharesCatalogReads() async throws {
        let store = makeStore()
        defer { store.shutdown() }
        store.start()
        for _ in 0..<4 {
            store.setHarness(.claude)
            store.setHarness(.codex)
        }
        try await waitUntil { store.catalog[.claude] != nil && store.catalog[.codex] != nil }
        for source in [Harness.codex, .claude] {
            let peer = try XCTUnwrap(store.peers[source])
            let status = try await peer.request("inspect")
            XCTAssertEqual(status["models"] as? Int, 1)
        }
        XCTAssertEqual(store.model, "codex-model")
    }

    func testOnlyTheLastOfSeveralQuickSelectionsReadsHistory() async throws {
        let store = makeStore()
        defer { store.shutdown() }
        for i in 0..<10 {
            store.open(try XCTUnwrap(DesktopSession(["id": "chat-\(i)"], harness: .codex)))
        }
        try await waitUntil { !store.loading }
        let peer = try XCTUnwrap(store.peers[.codex])
        let status = try await peer.request("inspect")
        XCTAssertEqual(status["reads"] as? Int, 1)
        XCTAssertEqual(store.selected?.threadID, "chat-9")
    }
}

extension LoadingStateTests {
    func testLoadMoreOnlyRequestsTheFilteredHarnessAndDropsRepeatedCursor() async throws {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            result = {}
            if message["method"] == "thread/list":
                result = {"data": [{"id": "older"}], "nextCursor": message["params"]["cursor"]}
            print(json.dumps({"id":message["id"], "result":result}), flush=True)
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        store.nextPage = [.codex: "page2", .claude: "claude2"]
        store.loadMore(from: .codex)
        try await waitUntil { store.paging.isEmpty }
        XCTAssertEqual(store.sessions.map(\.id), ["codex/older"])
        XCTAssertNil(store.peers[.claude])
        XCTAssertFalse(store.hasMore(from: .codex))
        XCTAssertTrue(store.hasMore(from: .claude))
        XCTAssertTrue(store.hasMore(from: nil))
    }
}

extension LoadingStateTests {
    func testLiveSidebarChangesOutlastOlderListResponse() async throws {
        let script = #"""
        import json, sys
        def event(method, **params):
            print(json.dumps(dict(method=method, params=params)))
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            result = {}
            if request["method"] == "thread/list":
                event("thread/name/updated", threadId="rename", threadName="Latest name")
                event("thread/name/updated", threadId="initial", threadName="Arrived first")
                event("thread/started", thread={"id":"created", "name":"New chat"})
                event("turn/started", threadId="running", turn={"id":"work"})
                event("turn/completed", threadId="done", turn={"id":"previous"})
                event("thread/archived", threadId="archived")
                result = {"data":[
                    {"id":"rename", "name":"Old", "cwd":"/updated"},
                    {"id":"initial", "name":"Original"},
                    {"id":"other", "name":"Different"},
                    {"id":"running", "status":{"type":"idle"}},
                    {"id":"done", "status":{"type":"active"}},
                    {"id":"archived"}
                ]}
            print(json.dumps({"id":request["id"],"result":result}), flush=True)
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        for id in ["rename", "other", "done", "running", "removed", "archived"] {
            var chat = try XCTUnwrap(DesktopSession(["id": id, "name": "Old"], harness: .codex))
            chat.active = id == "done"
            store.sessionIndex[chat.id] = chat
        }
        store.rebuildSessions()
        let peer = try await store.connect(.codex)
        try await store.fetchSessions(peer, after: nil, version: store.refreshVersion)
        XCTAssertEqual(store.sessions.count, 6)
        XCTAssertEqual(store.sessionIndex["codex/rename"]?.title, "Latest name")
        XCTAssertEqual(store.sessionIndex["codex/rename"]?.cwd, "/updated")
        XCTAssertEqual(store.sessionIndex["codex/initial"]?.title, "Arrived first")
        XCTAssertEqual(store.sessionIndex["codex/other"]?.title, "Different")
        XCTAssertEqual(store.sessionIndex["codex/created"]?.title, "New chat")
        XCTAssertEqual(store.sessionIndex["codex/running"]?.active, true)
        XCTAssertEqual(store.sessions.first?.id, "codex/running")
        XCTAssertEqual(store.sessionIndex["codex/done"]?.active, false)
        XCTAssertNil(store.sessionIndex["codex/archived"])
        XCTAssertNil(store.sessionIndex["codex/removed"])
    }

    func testVisitingSearchResultUsesFreshestMetadataAndAddsUnlistedChatToSidebar() throws {
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        let search = try XCTUnwrap(DesktopSession(["id": "chat", "name": "Old"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        store.threadStates[search.id] = state
        navigation.visit(search, store: store)
        XCTAssertEqual(store.sessions.map(\.id), [search.id])
        store.newChat()
        store.receive(["method": "thread/name/updated", "params": ["threadId": "chat", "threadName": "New"]], from: .codex)
        navigation.visit(search, store: store)
        XCTAssertEqual(store.selected?.title, "New")
        XCTAssertEqual(store.sessionIndex[search.id]?.title, "New")
    }
}

extension LoadingStateTests {
    func testRefreshWithinSameVersionDiscardsEarlierListAndBreaksCursorCycle() async throws {
        let script = #"""
        import json, sys
        pending = None
        def answer(i, title, cursor):
            print(json.dumps(dict(id=i, result=dict(data=[dict(id=title)], nextCursor=cursor))), flush=True)
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            i = request["id"]
            if request["method"] != "thread/list":
                print(json.dumps(dict(id=i, result={})), flush=True)
            elif "cursor" in request["params"]:
                cursor = request["params"]["cursor"]
                answer(i, cursor, "second" if cursor == "first" else "first")
            elif pending is None:
                pending = i
            else:
                answer(i, "new", "first")
                answer(pending, "old", "stale")
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        let peer = try await store.connect(.codex)
        let version = store.refreshVersion
        let first = Task { try await store.fetchSessions(peer, after: nil, version: version) }
        try await waitUntil { store.sessionReads[.codex] != nil }
        try await store.fetchSessions(peer, after: nil, version: version)
        try await first.value
        XCTAssertEqual(store.sessions.map(\.threadID), ["new"])
        XCTAssertEqual(store.nextPage[.codex], "first")
        for page in ["first", "second"] {
            try await store.fetchSessions(peer, after: page, version: version)
        }
        XCTAssertFalse(store.hasMore(from: .codex))
        XCTAssertEqual(Set(store.sessions.map(\.threadID)), ["new", "first", "second"])
        XCTAssertTrue(store.sessionReads.isEmpty)
    }
}

extension LoadingStateTests {
    func testRepeatedUsageRequestsShareAReadAndLateRepliesCannotRestoreDisconnectedUsage() async throws {
        let runtime = #"""
        import json, sys, time
        count = 0
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            if message["method"] == "account/rateLimits/read":
                count += 1
                time.sleep(0.03)
            result = {"count": count, "rateLimits": {"primary": {"usedPercent": count}}}
            print(json.dumps({"id": message["id"], "result": result}), flush=True)
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", runtime])
        }
        defer { store.shutdown() }
        let first = try await store.connect(.codex)
        defer { first.shutdown() }
        for _ in 0..<10 { store.refreshUsageIfNeeded(.codex) }
        try await waitUntil { store.usage[.codex] != nil }
        let statistics = try await first.request("count")
        XCTAssertEqual(statistics["count"] as? Int, 1)

        store.usageReadAt[.codex] = nil
        let pending = Task { await store.fetchUsage(first, version: store.refreshVersion) }
        try await waitUntil { store.usageReadAt[.codex] != nil }
        first.onExit?("Lost connection")
        await pending.value
        XCTAssertNil(store.usage[.codex])
        XCTAssertNil(store.usageReadAt[.codex])

        _ = try await store.connect(.codex)
        store.refreshUsageIfNeeded(.codex)
        try await waitUntil { store.usage[.codex] != nil }
        XCTAssertEqual(store.usage[.codex]?.remaining, 99)
    }
}
