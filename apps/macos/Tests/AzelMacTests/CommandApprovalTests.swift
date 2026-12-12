import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class CommandApprovalTests: XCTestCase {
    func testExplicitDecisionsAndUnsupportedOptionsRoundTripWithoutGrantingImplicitAccess() async throws {
        let script = #"""
        import json, sys
        replies = {}
        for line in sys.stdin:
            packet = json.loads(line)
            if "id" not in packet:
                continue
            if packet.get("method") == "inspect":
                print(json.dumps({"id": packet["id"], "result": replies}), flush=True)
            elif "method" in packet:
                print(json.dumps({"id": packet["id"], "result": {}}), flush=True)
            else:
                replies[packet["id"]] = packet.get("result", {}).get("decision", "error" if "error" in packet else "missing")
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        store.selected = DesktopSession(["id": "t"], harness: .codex)
        let peer = try await store.connect(.codex)
        func request(_ id: String, _ choices: [Any]?) {
            var params: JSONObject = ["threadId": "t"]
            params["availableDecisions"] = choices
            store.handleRequest(id: id, method: "item/commandExecution/requestApproval", params: params, from: .codex)
        }
        request("old", nil)
        XCTAssertEqual(store.approval?.choices, ["decline", "accept"])
        store.answer("codex:old", choice: "acceptForSession")
        XCTAssertEqual(store.approval?.id, "codex:old")
        store.answer("codex:old", choice: "decline")
        request("empty", [])
        request("unknown", [["acceptWithExecpolicyAmendment": ["ls"]]])
        XCTAssertNil(store.approval)
        request("offered", ["acceptForSession", "acceptForSession", "decline", "cancel"])
        XCTAssertEqual(store.approval?.choices, ["decline", "acceptForSession", "cancel"])
        store.answer("codex:offered", choice: "acceptForSession")
        let state = ThreadViewState()
        state.turnID = "current"
        store.threadStates["codex/t"] = state
        store.handleRequest(id: "late", method: "item/commandExecution/requestApproval",
                            params: ["threadId": "t", "turnId": "previous"], from: .codex)
        XCTAssertNil(store.approval)
        let replies = try await peer.request("inspect")
        XCTAssertEqual(replies as? [String: String], ["old": "decline", "empty": "error", "unknown": "error",
                                                      "offered": "acceptForSession", "late": "error"])
    }

    func testNetworkAndToolApprovalsShowDestinationAndScope() {
        let method = "item/commandExecution/requestApproval"
        let network = CommandApproval(method: method, params: [
            "networkApprovalContext": ["host": "example.org", "protocol": "https"],
            "additionalPermissions": ["fileSystem": ["read": ["/workspace/project"]]],
            "kind": "humanCommand", "availableDecisions": ["decline", "acceptForSession", "accept"]
        ], source: .codex)
        XCTAssertTrue(network.detail.contains("HTTPS · example.org"))
        XCTAssertTrue(network.detail.contains("fileSystem"))
        XCTAssertEqual(network.choices, ["decline", "accept"])
        let tool = CommandApproval(method: method, params: ["approvalId": "claude-tool:Read", "command": "notes.txt"], source: .claude)
        XCTAssertEqual(tool.detail, "Read\n\nnotes.txt")
        let files = CommandApproval(method: "item/fileChange/requestApproval", params: ["grantRoot": "/workspace"], source: .codex)
        XCTAssertTrue(files.detail.contains("/workspace"))
    }
}
