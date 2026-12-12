import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class ResumePerformanceTests: XCTestCase {
    func testResumingLongChat() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1", let path = env["AZEL_PERF_HISTORY"] else {
            throw XCTSkip("Set AZEL_PERF and AZEL_PERF_HISTORY to a thread/read JSON result.")
        }
        let script = #"""
        import json, sys
        with open(sys.argv[1]) as f:
            history = json.load(f)
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            result = history if message.get("method") == "thread/resume" else {}
            print(json.dumps({"id": message["id"], "result": result}), flush=True)
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script, path])
        }
        defer { store.shutdown() }
        let chat = try XCTUnwrap(DesktopSession(["id": "long"], harness: .codex))
        let peer = try await store.connect(.codex)
        var complete = false
        let start = ContinuousClock.now
        let prepare = Task {
            defer { complete = true }
            return try await store.prepareThread(chat, peer: peer, choices: store.composerChoices, directory: "/tmp",
                                                 project: nil, title: "Continuing chat")
        }
        var last = start
        var longest = Duration.zero
        while !complete {
            try await Task.sleep(for: .milliseconds(1))
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        let (_, state) = try await prepare.value
        XCTAssertTrue(state.resumed)
        XCTAssertFalse(state.items.isEmpty)
        print("PERF resumed \(state.items.count) items in \(last - start), largest main actor gap \(longest)")
    }
}
