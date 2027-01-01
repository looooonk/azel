import XCTest
@testable import AzelMac

@MainActor
final class AutomaticTitleTests: XCTestCase {
    func testNewChatsOnly() {
        XCTAssertNil(ThreadViewState().pendingTitle)
        let start: JSONObject = ["thread": ["id": "new"]]
        XCTAssertNotNil(NewChatTitle(start: start, harness: .claude))
        XCTAssertNotNil(NewChatTitle(start: start, harness: .codex))
        XCTAssertNil(NewChatTitle(start: start, harness: .antigravity))
        for field: JSONObject in [["ephemeral": true], ["name": "Mine"], ["preview": "Hello"],
                                  ["parentThreadId": "parent"], ["forkedFromId": "parent"], ["turns": [["id": "old"]]]] {
            XCTAssertNil(NewChatTitle(start: ["thread": field], harness: .codex))
        }
    }

    func testManualTitleWinsAndTemporaryEventsStayHidden() throws {
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "real"], harness: .codex))
        store.sessionIndex[chat.id] = chat
        store.sessions = [chat]
        store.selected = chat
        let request = CodexTitleRequest(target: chat.id)
        store.titleRequests["hidden"] = request
        store.receive(["method": "turn/started", "params": ["threadId": "hidden", "turn": ["id": "turn"]] as JSONObject], from: .codex)
        store.receive(["method": "thread/name/updated", "params": ["threadId": "real", "threadName": "Manual"]], from: .codex)
        XCTAssertTrue(request.cancelled)
        XCTAssertEqual(store.selected?.title, "Manual")
        XCTAssertEqual(store.sessions.map(\.title), ["Manual"])
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertFalse(store.busy)
    }

    func testShortStructuredTitleAndToolIsolation() {
        XCTAssertEqual(CodexTitleRequest.parse(#"{"title":"  Sort café menus  "}"#), "Sort café menus")
        for bad in ["{}", "bad", #"{"title":"two\nlines"}"#, #"{"title":" "}"#, #"{"title":"This generated conversation title is too long"}"#] {
            XCTAssertNil(CodexTitleRequest.parse(bad))
        }
        let params = CodexTitleRequest.parameters(["mcp_servers": ["server": ["enabled": true]]],
                                                  cwd: "/tmp", provider: "local", model: "custom")
        XCTAssertEqual(params["modelProvider"] as? String, "local")
        XCTAssertEqual(params["ephemeral"] as? Bool, true)
        let config = params["config"] as? JSONObject
        XCTAssertEqual(config?["mcp_servers"] as? [String: [String: Bool]], ["server": ["enabled": false]])

        // Codex rejects the whole request if the managed run's own server loses its command.
        let managed = CodexTitleRequest.parameters(["mcp_servers": ["azel_agents": ["command": "helper"]]],
                                                   cwd: "/tmp", provider: "local", model: "custom")
        let servers = (managed["config"] as? JSONObject)?["mcp_servers"] as? [String: JSONObject]
        XCTAssertEqual(servers?["azel_agents"]?["enabled"] as? Bool, false)
        XCTAssertNotNil(servers?["azel_agents"]?["command"])
    }

    func testDisabledFirstTurnAndReopenedSessionsStayUnnamed() async throws {
        let fixture = #"""
        import json, sys
        calls = []
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req: continue
            method = req['method']
            calls.append(method)
            result = {}
            if method == 'thread/start':
                result = {'thread': {'id': 'fresh', 'cwd': '/tmp'}, 'model': 'example', 'modelProvider': 'openai'}
            elif method == 'turn/start':
                turn = {'id': str(len(calls)), 'status': 'completed', 'items': []}
                result = {'turn': turn}
                print(json.dumps({'method': 'turn/completed', 'params': {'threadId': req['params']['threadId'], 'turn': turn}}))
            elif method == 'fixture/calls':
                result = {'calls': calls}
            print(json.dumps({'id': req['id'], 'result': result}), flush=True)
        """#
        for harness in [Harness.codex, .claude] {
            let store = DesktopStore { source in
                RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", fixture])
            }
            defer { store.shutdown() }
            store.harness = harness
            store.cwd = "/tmp"
            let peer = try await store.connect(harness)
            store.chatDefaults.automaticTitles = false
            for prompt in ["First", "Second", "Reopened"] {
                if prompt == "Reopened" {
                    let state = ThreadViewState()
                    state.resumed = true
                    store.threadStates[try XCTUnwrap(store.selected?.id)] = state
                }
                store.draft = prompt
                store.send()
                let deadline = ContinuousClock.now + .seconds(5)
                while store.sending || store.busy {
                    guard ContinuousClock.now < deadline else { throw DesktopError("Fixture timed out.") }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertNil(store.notice)
                let state = try XCTUnwrap(store.threadStates[try XCTUnwrap(store.selected?.id)])
                XCTAssertNil(state.pendingTitle)
                XCTAssertFalse(state.generatingTitle)
                store.chatDefaults.automaticTitles = true
            }
            let report = try await peer.request("fixture/calls")
            let calls = try XCTUnwrap(report["calls"] as? [String])
            XCTAssertEqual(calls.filter { $0 == "turn/start" }.count, 3)
            XCTAssertEqual(calls.filter { $0 == "thread/start" }.count, 1)
            XCTAssertFalse(calls.contains("thread/title/generate"))
            XCTAssertFalse(calls.contains("config/read"))
        }
    }

    func testLiveCodex() async throws { try await check(.codex, model: "gpt-6-luna") }
    func testLiveClaude() async throws { try await check(.claude, model: "claude-haiku-5-5") }

    private func check(_ harness: Harness, model: String) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_TITLES"] == "1" else { throw XCTSkip("Opt-in live title test") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-title-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        store.chooseModel(try XCTUnwrap(store.models.first { $0.id == model || (harness == .claude && $0.name.contains("Haiku") && $0.name.contains("5.5")) }).id)
        store.effort = "medium"
        store.permission = "Read only"
        let prompt = harness == .codex
            ? "日食が毎月起きない理由を一文で説明してください。"
            : "일식이 매달 일어나지 않는 이유를 한 문장으로 설명해 주세요."
        store.draft = prompt
        store.send()
        let deadline = ContinuousClock.now + .seconds(75)
        while store.selected == nil || store.sending || store.busy || store.threadStates.values.contains(where: { $0.generatingTitle }) {
            if let notice = store.notice { throw DesktopError(notice) }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let session = try XCTUnwrap(store.selected)
        print("\(harness.title) generated title: \(session.title)")
        if harness.bridged { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        let read = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        let history = try XCTUnwrap(read["thread"] as? JSONObject)
        XCTAssertEqual(history["name"] as? String, session.title)
        XCTAssertLessThanOrEqual(session.title.count, 36)
        XCTAssertNotEqual(session.title, "New chat")
        XCTAssertNotEqual(session.title, prompt)
        let expectedScript = harness == .codex ? #"[\p{Han}\p{Hiragana}\p{Katakana}]"# : #"\p{Hangul}"#
        XCTAssertNotNil(session.title.range(of: expectedScript, options: .regularExpression))
        XCTAssertEqual((history["turns"] as? [JSONObject])?.count, 1)
        XCTAssertTrue(store.titleRequests.isEmpty)
    }
}
