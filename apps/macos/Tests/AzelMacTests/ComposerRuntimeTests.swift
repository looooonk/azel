import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class ComposerRuntimeTests: XCTestCase {
    func testArchiveEligibilityIncludesAutonomousGoalBetweenTurns() {
        let store = DesktopStore()
        let id = "codex/goal-thread"
        let state = ThreadViewState()
        store.threadStates[id] = state
        state.goal = ComposerGoal(["objective": "Review the project", "status": "active"])
        XCTAssertFalse(store.canArchive(id))
        state.goal = ComposerGoal(["objective": "Review the project", "status": "paused"])
        XCTAssertTrue(store.canArchive(id))
    }

    func testApprovalsFollowTheirConversationAndItsNestedAgents() throws {
        let store = DesktopStore()
        let a = try XCTUnwrap(DesktopSession(["id": "a"], harness: .codex))
        let b = try XCTUnwrap(DesktopSession(["id": "b"], harness: .codex))
        let c = try XCTUnwrap(DesktopSession(["id": "a"], harness: .claude))
        store.selected = a
        for (child, parent) in [("child", "a"), ("grandchild", "child")] {
            store.receive(["method": "thread/started", "params": ["thread": ["id": child, "parentThreadId": parent]]], from: .codex)
        }
        for (id, session, source) in [("nested", "grandchild", Harness.codex), ("other", "b", .codex), ("claude", "a", .claude)] {
            store.handleRequest(id: id, method: "item/commandExecution/requestApproval", params: ["threadId": session], from: source)
        }
        for (session, expected) in [(a, "codex:nested"), (b, "codex:other"), (c, "claude:claude"), (nil, nil), (a, "codex:nested")] {
            store.selected = session
            store.updateDisplay()
            XCTAssertEqual(store.approval?.id, expected)
        }
        XCTAssertEqual(store.approvals.count, 3)
    }

    func testFailedTurnCanRetryInTheSameChatWithItsDraftAndMentions() async throws {
        let fixture = #"""
        import json, sys
        started = attempts = 0
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req: continue
            method, params = req.get('method'), req.get('params', {})
            result = {}
            if method == 'thread/start':
                started += 1
                result = {'thread':{'id':str(started),'cwd':'/tmp'}}
            elif method == 'turn/start':
                attempts += 1
                if attempts == 1:
                    print(json.dumps({'id':req['id'],'error':{'code':-1,'message':'Try again'}}),flush=True)
                    continue
                result = {'turn':{'id':'retry'}}
                print(json.dumps({'method':'turn/completed','params':{'threadId':params['threadId'],
                    'turn':{'id':'retry','status':'completed','items':[{'id':'received','type':'agentMessage',
                        'text':params['collaborationMode']['mode']+' '+params['input'][1]['path']}]}}}),flush=True)
            print(json.dumps({'id':req['id'],'result':result}),flush=True)
        """#
        let store = DesktopStore { source in RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                          arguments: ["-u", "-c", fixture]) }
        defer { store.shutdown() }
        let mention = try XCTUnwrap(ComposerPlugin(["id": "test@local", "name": "test", "installed": true, "enabled": true]))
        store.mentions = [mention]
        store.model = "example"
        store.cwd = "/tmp"
        store.draft = "hello"
        store.planMode = true
        func settle() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while store.sending {
                guard ContinuousClock.now < deadline else { throw DesktopError("Fixture timed out.") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        store.send()
        store.stop()
        try await settle()
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.draft, "hello")
        store.send()
        try await settle()
        XCTAssertEqual(store.notice, "Try again")
        XCTAssertEqual(store.mentions, [mention])
        XCTAssertEqual(store.draft, "hello")
        store.send()
        store.planMode = false
        try await settle()
        XCTAssertEqual(store.selected?.threadID, "1")
        // The fixture never reports the request, so the copy shown on sending stays, once.
        XCTAssertEqual(store.messages.filter { $0.role == .user }.map(\.text), ["hello\nplugin://test@local"])
        XCTAssertEqual(store.messages.first { $0.role == .assistant }?.text, "plan plugin://test@local")
        XCTAssertFalse(store.busy)
        XCTAssertTrue(store.mentions.isEmpty)
        XCTAssertTrue(store.draft.isEmpty)
    }

    func testChoicesCapturePlanModeAndUseProjectPermissionPrecedence() throws {
        let plugin = try XCTUnwrap(ComposerPlugin(["name": "design", "id": "design@local", "installed": true, "enabled": true]))
        XCTAssertEqual(plugin.input as NSDictionary, ["type": "mention", "name": "design", "path": "plugin://design@local"])
        let config: JSONObject = ["default_permissions": "older", "sandbox_mode": "workspace-write",
                                  "sandbox_workspace_write": ["network_access": true, "writable_roots": ["/shared"]] as JSONObject]
        let configured = try XCTUnwrap(ConfiguredPermissions(["config": config, "layers": [["config": ["sandbox_mode": "workspace-write"]]]]))
        let choices = ComposerChoices(harness: .codex, permission: ConfiguredPermissions.title, model: "model", effort: "high",
                                      fastTier: nil, planMode: true, configured: configured)
        let turn = choices.turnParameters(roots: ["/extra"])
        XCTAssertEqual(turn["collaborationMode"] as? NSDictionary,
                       ["mode": "plan", "settings": ["model": "model", "reasoning_effort": "high", "developer_instructions": NSNull()] as JSONObject] as NSDictionary)
        XCTAssertEqual((turn["sandboxPolicy"] as? JSONObject)?["writableRoots"] as? [String], ["/shared"])
        XCTAssertEqual((turn["sandboxPolicy"] as? JSONObject)?["networkAccess"] as? Bool, true)
        XCTAssertNil(turn["permissions"])
        XCTAssertNil(choices.threadParameters["sandboxPolicy"])
    }
}
