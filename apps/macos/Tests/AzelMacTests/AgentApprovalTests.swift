import XCTest
@testable import AzelMac

@MainActor
final class AgentApprovalTests: XCTestCase {
    private let method = "item/commandExecution/requestApproval"
    private var requestParams: JSONObject {
        ["threadId": "child", "turnId": "turn", "command": "preview", "kind": "command",
         "azelTool": ["name": "Bash", "input": ["command": "private command", "timeout": 700]],
         "availableDecisions": ["decline", "accept", "acceptForSession"]]
    }

    private func fixture(_ permission: String = "Full Access") throws -> (DesktopStore, AgentRun, RuntimePeer) {
        let store = DesktopStore()
        let parent = ComposerChoices(harness: .codex, permission: permission, model: "model", effort: "medium", fastTier: nil)
        let run = try AgentRun(store: store, plan: AgentPlan(), choices: parent, directory: "/", roots: [], original: "")
        run.record.slots = [AgentSlot(id: "a1", harness: .claude, model: "model", effort: "medium")]
        run.record.slots[0].begin("Run the test")
        run.record.slots[0].thread = "child"
        run.record.slots[0].status = .running
        run.turns["a1"] = "turn"
        run.progress["a1"] = AgentProgress()
        let script = #"""
        import json, sys
        answers = []
        for line in sys.stdin:
            packet = json.loads(line)
            if packet.get("method") == "inspect":
                print(json.dumps({"id": packet["id"], "result": {"answers": answers}}), flush=True)
            elif "result" in packet:
                answers.append([packet["id"], packet["result"]["decision"]])
        """#
        let peer = RuntimePeer(harness: .claude, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", script])
        try peer.launch()
        run.peers["a1"] = peer
        return (store, run, peer)
    }

    private func inspect(_ run: AgentRun) async throws -> String {
        let review = try await run.perform("azel_review_request", sender: "parent", args: ["slot": "a1"])
        let tool = try XCTUnwrap(review["tool"] as? JSONObject)
        XCTAssertEqual(tool["name"] as? String, "Bash")
        let input = try XCTUnwrap(tool["input"] as? JSONObject)
        XCTAssertEqual(input["command"] as? String, "private command")
        XCTAssertEqual(input["timeout"] as? Int, 700)
        return try XCTUnwrap(review["request_id"] as? String)
    }

    private func answer(_ run: AgentRun, _ id: String, _ decision: String, sender: String = "parent",
                        rejected: Bool = false) async throws {
        do {
            _ = try await run.perform("azel_answer_request", sender: sender,
                                      args: ["slot": "a1", "request_id": id, "decision": decision])
            if rejected { XCTFail("Unexpected decision accepted") }
        } catch is DesktopError where rejected {}
    }

    func testParentWaitAndTwoPendingRequestsOnlyAllowOneTimeAnswers() async throws {
        let (store, run, peer) = try fixture()
        defer { run.close() }
        let wait = Task { try await run.perform("azel_wait", sender: "parent", args: ["timeout_ms": 3000]) }
        await Task.yield()
        for id in ["first", "second"] {
            await run.receive(["id": id, "method": method, "params": requestParams], role: "a1", peer: peer, time: 0)
        }
        let wake = try await wait.value
        XCTAssertTrue((wake["alerts"] as? [String])?.first?.contains("azel_review_request") == true)
        XCTAssertEqual(run.progress["a1"]?.decision, "parentApproval")
        XCTAssertFalse(String(describing: wake).contains("private command"))
        do {
            _ = try await run.perform("azel_review_request", sender: "a1", args: ["slot": "a1"])
            XCTFail("Child inspected a request")
        } catch is DesktopError {}
        let first = try await inspect(run)
        XCTAssertFalse(String(describing: wake).contains(first))
        try await answer(run, first, "approve", sender: "a1", rejected: true)
        try await answer(run, first, "acceptForSession", rejected: true)
        try await answer(run, first, "approve")
        XCTAssertNotNil(run.alerts["a1"])
        let second = try await inspect(run)
        XCTAssertNotEqual(first, second)
        try await answer(run, first, "approve", rejected: true)
        try await answer(run, second, "decline")
        let wire = try await peer.request("inspect")
        XCTAssertEqual(wire["answers"] as? [[String]], [["first", "accept"], ["second", "decline"]])
        XCTAssertTrue(store.approvals.isEmpty)
        XCTAssertNil(run.progress["a1"]?.decision)
        XCTAssertEqual(run.turns["a1"], "turn")
        XCTAssertEqual(run.record.slots[0].status, .running)
    }

    func testReusedRequestIDAndUserDecisionInvalidateParentReview() async throws {
        let (store, run, peer) = try fixture()
        defer { run.close() }
        let parent = try XCTUnwrap(DesktopSession(["id": "parent"], harness: .codex))
        run.attach(parent)
        store.selected = parent
        let packet: JSONObject = ["id": "same", "method": method, "params": requestParams]
        await run.receive(packet, role: "a1", peer: peer, time: 0)
        let first = try await inspect(run)
        await run.receive(["method": "serverRequest/resolved", "params": ["requestId": "same"]], role: "a1", peer: peer, time: 1)
        await run.receive(packet, role: "a1", peer: peer, time: 2)
        let second = try await inspect(run)
        try await answer(run, first, "approve", rejected: true)
        try await answer(run, second, "ask_user")
        XCTAssertEqual(run.progress["a1"]?.decision, "userApproval")
        try await answer(run, second, "approve", rejected: true)
        store.answer(try XCTUnwrap(store.approval?.id), choice: "decline")
        await run.receive(packet, role: "a1", peer: peer, time: 3)
        let third = try await inspect(run)
        let pending = try XCTUnwrap(store.approval)
        store.handleRequest(id: "other", method: method, params: ["threadId": "parent"], from: .codex)
        XCTAssertEqual(store.approval?.id, "codex:other")
        store.approvals.removeAll { $0.id == "codex:other" }
        store.updateDisplay()
        store.takeOver(pending)
        XCTAssertEqual(run.progress["a1"]?.decision, "userApproval")
        try await answer(run, third, "approve", rejected: true)
        store.answer(try XCTUnwrap(store.approval?.id), choice: "decline")
        try await answer(run, third, "approve", rejected: true)
        let wire = try await peer.request("inspect")
        XCTAssertEqual(wire["answers"] as? [[String]], [["same", "decline"], ["same", "decline"]])
    }

    func testBusyParentGetsAQuietAlertAndOneIdleReminder() async throws {
        let (store, run, peer) = try fixture()
        defer { run.close() }
        let script = #"""
        import json, sys
        alerts = []
        for line in sys.stdin:
            packet = json.loads(line)
            if packet.get("method") in ["turn/steer", "turn/start"]:
                alerts.append(packet)
            if "id" in packet:
                print(json.dumps({"id": packet["id"], "result": {"alerts": alerts}}), flush=True)
        """#
        let parent = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                 arguments: ["-u", "-c", script])
        try parent.launch()
        run.peers["parent"] = parent
        run.turns["parent"] = "busy"
        run.attach(try XCTUnwrap(DesktopSession(["id": "parent"], harness: .codex)))
        await run.receive(["id": "request", "method": method, "params": requestParams], role: "a1", peer: peer, time: 0)
        let deadline = ContinuousClock.now + .seconds(3)
        while run.sendingAlerts, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(run.alerts.isEmpty)
        XCTAssertEqual(store.approvals.count, 1)
        run.turns["parent"] = nil
        run.advance()
        XCTAssertTrue(run.continuing)
        await Task.yield()
        run.continuing = false
        run.advance()
        XCTAssertFalse(run.continuing)
        var alerts: [JSONObject] = []
        repeat {
            try await Task.sleep(for: .milliseconds(10))
            let reply = try await parent.request("inspect")
            alerts = try XCTUnwrap(reply["alerts"] as? [JSONObject])
        } while alerts.count < 2 && ContinuousClock.now < deadline
        XCTAssertEqual(alerts.compactMap { $0["method"] as? String }, ["turn/steer", "turn/start"])
        for alert in alerts {
            XCTAssertTrue(String(describing: alert).contains("azel_review_request"))
            XCTAssertFalse(String(describing: alert).contains("private command"))
        }
        let id = try await inspect(run)
        run.interrupt("a1")
        try await answer(run, id, "approve", rejected: true)
        XCTAssertTrue(store.approvals.isEmpty)
    }

    func testRestrictedOrIncompleteRequestsStayManual() async throws {
        for permission in ["Ask for approval", "Full Access"] {
            let (store, run, peer) = try fixture(permission)
            defer { run.close() }
            let exclusions: [JSONObject] = [
                ["kind": "humanCommand"], ["kind": "writeStdin"], ["grantRoot": "/"],
                ["networkApprovalContext": ["host": "example.org"]], ["additionalPermissions": ["network": true]],
                ["turnId": "previous"], ["threadId": "another"], ["azelTool": NSNull()],
                ["reason": String(repeating: "a", count: 9000)], ["availableDecisions": ["decline", "acceptForSession"]]
            ]
            for (index, changes) in exclusions.enumerated() {
                let params = requestParams.merging(changes) { _, new in new }
                await run.receive(["id": index, "method": method, "params": params], role: "a1", peer: peer, time: 0)
            }
            XCTAssertTrue(store.approvals.allSatisfy { $0.review == nil })
            XCTAssertNil(run.review(for: "a1", peer: peer, method: "item/tool/requestUserInput", params: requestParams))
            XCTAssertNil(run.review(for: "a1", peer: peer, method: "item/permissions/requestApproval", params: requestParams))
            XCTAssertEqual(run.review(for: "a1", peer: peer, method: method, params: requestParams) != nil, permission == "Full Access")
            run.reviewSlots.insert("a1")
            XCTAssertNil(run.review(for: "a1", peer: peer, method: method, params: requestParams))
        }
    }
}
