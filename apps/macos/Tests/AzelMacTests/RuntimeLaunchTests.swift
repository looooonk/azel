import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class RuntimeLaunchTests: XCTestCase {
    private static func peer(_ harness: Harness, delay: Double = 0) -> RuntimePeer {
        let script = #"""
        import json, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            if "id" in request:
                if request["method"] == "initialize": time.sleep(float(sys.argv[1]))
                print(json.dumps({"id": request["id"], "result": {}}), flush=True)
        """#
        return RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                           arguments: ["-u", "-c", script, String(delay)])
    }

    func testClosingDuringInitializationDoesNotKeepOrPublishThePendingConnection() async throws {
        var pending: RuntimePeer?
        let store = DesktopStore { harness in
            let peer = Self.peer(harness, delay: 0.15)
            pending = peer
            return peer
        }
        defer { store.shutdown() }
        let joining = Task { try await store.connect(.codex) }
        let deadline = ContinuousClock.now + .seconds(1)
        while pending == nil && ContinuousClock.now < deadline { await Task.yield() }
        let candidate = try XCTUnwrap(pending)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(store.peers[.codex])
        store.shutdown()
        do {
            _ = try await joining.value
            XCTFail("Published a connection after closing the workspace")
        } catch {}
        XCTAssertTrue(candidate.closed)
        XCTAssertTrue(store.peers.isEmpty)
        XCTAssertTrue(store.connecting.isEmpty)
        do {
            _ = try await store.connect(.codex)
            XCTFail("Deferred connection reopened a closed store")
        } catch is CancellationError {}
        XCTAssertTrue(candidate === pending)
    }

    func testSimultaneousConnectionsShareOnePeer() async throws {
        var launches = 0
        let store = DesktopStore { harness in
            launches += 1
            return Self.peer(harness)
        }
        defer { store.shutdown() }
        let requests = (1...8).map { _ in Task { try await store.connect(.codex) } }
        for request in requests {
            let peer = try await request.value
            XCTAssertTrue(peer === store.peers[.codex])
        }
        XCTAssertEqual(launches, 1)
        XCTAssertTrue(store.connecting.isEmpty)
    }

    func testThreeRuntimeLaunches() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for index in 1...8 {
            let store = DesktopStore { Self.peer($0) }
            defer { store.shutdown() }
            let start = ContinuousClock.now
            let requests = Harness.allCases.map { harness in Task { try await store.connect(harness) } }
            var last = start
            var longest = Duration.zero
            while store.peers.count < requests.count && ContinuousClock.now - start < .seconds(2) {
                try await Task.sleep(for: .milliseconds(1))
                let now = ContinuousClock.now
                longest = max(longest, now - last)
                last = now
            }
            print("PERF launch \(index) \(last - start), longest gap \(longest)")
            for request in requests { _ = try await request.value }
            XCTAssertEqual(store.peers.count, requests.count)
        }
    }
}
