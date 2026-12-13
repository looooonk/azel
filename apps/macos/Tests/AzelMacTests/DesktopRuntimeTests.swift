import Foundation
import XCTest
@testable import AzelMac

final class DesktopRuntimeTests: XCTestCase {
    @MainActor func testSmallFragmentedRepliesAndInterleavedApprovalReachCorrectCaller() async throws {
        // The first JSON packet is split across writes and the second arrives in
        // the same read as an approval. A reader waiting for 64 KiB deadlocks.
        let script = #"""
        import json, os, sys
        def send(obj):
            line = json.dumps(obj) + "\n"
            sys.stdout.write(line[:4]); sys.stdout.flush()
            sys.stdout.write(line[4:]); sys.stdout.flush()
        for line in sys.stdin:
            message = json.loads(line)
            if message.get("method") == "first":
                send({"id": "approval", "method": "item/fileChange/requestApproval", "params": {"threadId": "t"}})
                send({"id": message["id"], "result": {"n": 1, "inheritedEnvironment": os.getenv("PATH") == message["params"]["expectedPath"]}})
            elif message.get("id") == "approval":
                send({"method": "approvalReceived", "params": message["result"]})
            elif message.get("method") == "quit":
                break
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", script])
        let approval = expectation(description: "Server receives the user's response")
        peer.onMessage = { message, _ in
            if message["method"] as? String == "approvalReceived" {
                XCTAssertEqual((message["params"] as? JSONObject)?["decision"] as? String, "decline")
                approval.fulfill()
            } else if let id = message["id"] {
                try? peer.write(["id": id, "result": ["decision": "decline"]])
            }
        }
        try peer.launch()
        defer { peer.shutdown() }
        let first = try await peer.request("first", ["expectedPath": ProcessInfo.processInfo.environment["PATH"] ?? ""])
        XCTAssertEqual(first["inheritedEnvironment"] as? Bool, true)
        XCTAssertEqual(first["n"] as? Int, 1)
        await fulfillment(of: [approval], timeout: 5)
        do { _ = try await peer.request("quit"); XCTFail("The outstanding call must fail on EOF") }
        catch { XCTAssertTrue(error.localizedDescription.contains("disconnected")) }
    }

    @MainActor func testResumeInstallsSnapshotBeforeAnImmediatelyFollowingDelta() async throws {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            reply = {"id": message["id"], "result": {"text": "before"}}
            delta = {"method": "item/agentMessage/delta", "params": {"delta": " after"}}
            print(json.dumps(reply) + "\n" + json.dumps(delta), flush=True)
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", script])
        let received = expectation(description: "Received the first delta after resume")
        var text = ""
        peer.onMessage = { message, _ in
            text += (message["params"] as? JSONObject)?["delta"] as? String ?? ""
            received.fulfill()
        }
        try peer.launch()
        defer { peer.shutdown() }
        _ = try await peer.request("thread/resume") { result in
            // Suspend while the next packet is already available to the reader.
            try? await Task.sleep(for: .milliseconds(30))
            text = result["text"] as? String ?? ""
        }
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(text, "before after")
    }

    @MainActor func testStreamCompletionReconcilesOnlyTheOwningConversation() throws {
        let store = DesktopStore()
        let thread = try XCTUnwrap(DesktopSession(["id": "same"], harness: .codex))
        store.selected = thread
        let state = ThreadViewState()
        store.threadStates[thread.id] = state
        func notify(_ method: String, _ fields: JSONObject, from harness: Harness = .codex) {
            var params = fields
            params["threadId"] = thread.threadID
            store.receive(["method": method, "params": params], from: harness)
        }
        notify("turn/started", ["turn": ["id": "turn"]])
        notify("item/agentMessage/delta", ["itemId": "m", "delta": "wrong client"], from: .claude)
        notify("item/agentMessage/delta", ["itemId": "m", "delta": "part"])
        notify("item/completed", ["item": ["type": "agentMessage", "id": "m", "text": "complete"]])
        notify("turn/completed", ["turn": ["id": "turn", "status": "completed", "durationMs": 780]])
        XCTAssertEqual(store.messages.map(\.text), ["complete", "Took 1s"])
        XCTAssertFalse(store.busy)
    }

    @MainActor func testResolvedApprovalCannotSubmitTheNextCommand() {
        let store = DesktopStore()
        let source = Harness.codex
        store.selected = DesktopSession(["id": "one"], harness: source)
        store.peers[source] = RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        for id in ["first", "second"] {
            store.handleRequest(id: id, method: "item/commandExecution/requestApproval",
                                params: ["threadId": "one", "command": id], from: source)
        }
        let oldID = store.approval?.id
        store.receive(["method": "serverRequest/resolved", "params": ["requestId": "first"]], from: source)
        XCTAssertEqual(store.approval?.id, "codex:second")
        store.answer(oldID ?? "", choice: "accept")
        XCTAssertEqual(store.approval?.id, "codex:second")
        XCTAssertEqual(store.approvals.count, 1)
    }

    func testReadingAnotherWritersSnapshotDoesNotAcquireItsRunningTurn() {
        let state = ThreadViewState()
        let snapshot: JSONObject = ["turns": [["id": "busy", "status": "inProgress", "startedAt": 120.0]]]
        state.applyHistory(snapshot)
        XCTAssertNil(state.turnID)
        XCTAssertNil(state.liveTurnStarted)
        state.applyHistory(snapshot, subscribed: true)
        XCTAssertEqual(state.turnID, "busy")
        XCTAssertEqual(state.liveTurnStarted, Date(timeIntervalSince1970: 120))
        state.applyHistory(["turns": []], subscribed: true)
        XCTAssertNil(state.turnID)
        XCTAssertNil(state.liveTurnStarted)
    }

    func testActivityAndSourcesRebuildFromArchivedConversation() {
        let state = ThreadViewState()
        let items: [JSONObject] = [
            ["type": "subAgentActivity", "id": "1", "agentThreadId": "child", "agentPath": "/root/design", "kind": "started"],
            ["type": "collabAgentToolCall", "id": "2", "receiverThreadIds": ["child"], "model": "local-model",
             "agentsStates": ["child": ["status": "completed", "message": "Reviewed."]]],
            ["type": "webSearch", "id": "3", "action": ["type": "openPage", "url": "https://swift.org/"],
             "results": [["title": "Swift", "url": "https://swift.org/"]]],
            ["type": "mcpToolCall", "id": "4", "server": "codex_apps", "tool": "read",
             "result": ["structuredContent": ["webViewLink": "https://docs.example.com/file?tab=2"]]],
            ["type": "agentMessage", "id": "5", "text": "See [the guide](https://example.org/guide)."],
            ["type": "commandExecution", "id": "6", "cwd": "/work",
             "commandActions": [["type": "read", "path": "notes.txt"]]],
        ]
        state.applyHistory(["turns": [["status": "completed", "items": items] as JSONObject]])
        XCTAssertEqual(state.activity.agents["child"]?.displayName, "design")
        XCTAssertEqual(state.activity.agents["child"]?.active, false)
        XCTAssertEqual(state.activity.agents["child"]?.summary, "Reviewed.")
        let providers = state.activity.sources.providers
        XCTAssertEqual(providers["Web search"]?.sortedLinks.map(\.title), ["Swift"])
        XCTAssertEqual(providers["ChatGPT App Tools"]?.sortedLinks.map(\.shortAddress), ["docs.example.com/file"])
        XCTAssertEqual(providers["ChatGPT App Tools"]?.sortedLinks.first?.url.query, "tab=2")
        XCTAssertEqual(providers["Cited links"]?.sortedLinks.first?.url.absoluteString, "https://example.org/guide")
        XCTAssertEqual(providers["Workspace"]?.sortedLinks.first?.url.path, "/work/notes.txt")
    }
}

extension DesktopRuntimeTests {
    func testBatchedDeltasKeepOrderAcrossFragmentsRequestsAndReplies() throws {
        let delta = #"{"method":"item/agentMessage/delta","params":{"delta":"🙂"}}"# + "\n"
        let events = String(repeating: delta, count: 129)
            + #"{"id":7,"method":"approval"}"# + "\n" + delta
            + #"{"id":1,"result":{}}"# + "\n" + delta
        let bytes = Array(events.utf8)
        let split = try XCTUnwrap(bytes.lastIndex(of: 0xF0)) + 1
        var decoder = RuntimePackets.Decoder()
        let groups = decoder.read(bytes[..<split]) + decoder.read(bytes[split...])
        XCTAssertEqual(groups.map(\.count), [64, 64, 1, 1, 1, 1, 1])
        XCTAssertEqual(groups.flatMap { $0 }.compactMap { $0["id"] as? Int }, [7, 1])
        let params = try XCTUnwrap(groups.last?.last?["params"] as? JSONObject)
        XCTAssertEqual(params["delta"] as? String, "🙂")
    }

    @MainActor func testClosingDuringBurstStopsDeliveryAndFailsPendingRequest() async throws {
        let script = #"""
        import sys
        sys.stdin.readline()
        sys.stdout.write('{"method":"item/agentMessage/delta"}\n' * 1024)
        sys.stdout.flush()
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", script])
        var count = 0
        peer.onMessage = { [weak peer] _, _ in
            count += 1
            peer?.shutdown()
        }
        try peer.launch()
        do { _ = try await peer.request("burst"); XCTFail("Should have disconnected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("closed")) }
        XCTAssertEqual(count, 1)
    }

    @MainActor func testLateEventsCannotFinishOrAppendToANewerTurn() throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "background"], harness: .codex))
        let state = ThreadViewState()
        store.sessionIndex[session.id] = session
        store.threadStates[session.id] = state
        func send(_ method: String, _ fields: JSONObject) {
            store.receive(["method": method, "params": fields.merging(["threadId": session.threadID]) { $1 }], from: .codex)
        }
        send("turn/started", ["turn": ["id": "active"]])
        send("item/agentMessage/delta", ["turnId": "active", "itemId": "a", "delta": "current"])
        send("item/agentMessage/delta", ["turnId": "earlier", "itemId": "b", "delta": "late"])
        send("turn/completed", ["turn": ["id": "earlier", "status": "completed"]])
        XCTAssertFalse(state.acknowledgeStart(["turn": ["id": "earlier"]]))
        XCTAssertTrue(state.acknowledgeStart(["turn": ["id": "active"]]))
        XCTAssertEqual(state.turnID, "active")
        XCTAssertEqual(state.items.map(\.text), ["current"])
        XCTAssertTrue(store.unread.isEmpty)
        XCTAssertEqual(store.sessions.first?.active, true)
        send("turn/completed", ["turn": ["id": "active", "status": "completed"]])
        XCTAssertFalse(state.acknowledgeStart(["turn": ["id": "active"]]))
        XCTAssertNil(state.turnID)
        XCTAssertTrue(store.unread.contains(session.id))
        XCTAssertEqual(store.sessions.first?.active, false)
    }

    func testChatTitlesUseFirstNonemptyLine() throws {
        let chat = try XCTUnwrap(DesktopSession(["id": "one", "name": " \r\n\t \n  🦊 title  \npreview"], harness: .codex))
        XCTAssertEqual(chat.title, "🦊 title")
        let fallback = try XCTUnwrap(DesktopSession(["id": "two", "name": " \t", "preview": "\n First\rSecond"], harness: .codex))
        XCTAssertEqual(fallback.title, "First")
        XCTAssertEqual(fallback.preview, "\n First\rSecond")
    }
}

extension DesktopRuntimeTests {
    @MainActor func testParsedItemsAndFollowingDeltasRemainInWireOrder() async throws {
        let script = #"""
        import json, sys
        def notify(method, **values):
            print(json.dumps({"method":method,"params":{"threadId":"active","turnId":"t",**values}}))
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            if request["method"] == "replay":
                notify("item/started", item={"id":"m", "type":"agentMessage","text":"[File](a.swift)"})
                notify("item/agentMessage/delta", itemId="m", delta=" tail")
                notify("item/completed", item={"id":"m","type":"agentMessage","text":""})
                notify("turn/completed", turn={"id":"t","status":"completed"})
            print(json.dumps({"id":request["id"],"result":{}}), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "active", "cwd": "/tmp/project"], harness: .codex))
        store.selected = session
        store.sessionIndex[session.id] = session
        let state = ThreadViewState()
        state.turnID = "t"
        store.threadStates[session.id] = state
        let peer = try await store.connect(.codex)
        _ = try await peer.request("replay")
        XCTAssertNil(state.turnID)
        XCTAssertEqual(store.messages.first?.text, "[File](a.swift) tail")
        XCTAssertEqual(store.messages.last?.role, .separator)
        XCTAssertEqual(store.activity.sources.providers["Cited links"]?.links.keys.first?.path, "/tmp/project/a.swift")
    }

    func testTurnBatchMatchesIndividualEventsWithReplayedAndPendingIDs() {
        let initial = (0..<100).map { ChatMessage(id: "c\($0)", role: .tool, text: "work", title: "command") }
        var updates = Array(initial.reversed())
        updates.append(ChatMessage(id: "new", role: .tool, text: "data", title: "command"))
        updates.append(ChatMessage(id: "new", role: .tool, text: "", title: "finished"))
        updates.append(ChatMessage(id: "echo", role: .user, text: "new request", title: "You", clientID: "local"))
        updates.append(ChatMessage(id: "echo", role: .user, text: "updated request", title: "You"))
        let serial = ThreadViewState(), batch = ThreadViewState()
        for state in [serial, batch] {
            state.items = initial + [initial[0]]
            state.hold(ChatMessage(id: "local", role: .user, text: "new request", title: "You"))
        }
        for update in updates { serial.put(update) }
        batch.putBatch(updates)
        XCTAssertEqual(batch.items, serial.items)
        XCTAssertEqual(batch.items.last?.text, "data")
        XCTAssertEqual(batch.items.first { $0.id == "local" }?.text, "updated request")
    }
}
