import AppKit
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    func testLargeFilePreview() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let text = String(repeating: "Record 0123456789: a line of output\r\n", count: 100_000)
        var load = Frames(), search = Frames()
        reportFootprint("before file preview")
        var source: PreviewSource!
        load.time { source = PreviewSource(text, ext: "txt", dark: false) }
        load.report("100k line preview")
        reportFootprint("with file preview")
        for query in ["Record", "missing", "line"] {
            var count = 0
            search.time {
                count = source.matchingLines(query).count
            }
            XCTAssertEqual(count, query == "missing" ? 0 : 100_000)
        }
        search.report("100k line preview search")
        reportFootprint("after file search")
    }
}

extension WorkspacePerformanceTests {
    func testRuntimeNotificationBurst() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let script = #"""
        import json, sys
        for line in sys.stdin:
            call = json.loads(line)
            packet = '{"method":"item/agentMessage/delta","params":{"itemId":"reply","turnId":"active","threadId":"test","delta":"word"}}\n'
            for i in range(150):
                sys.stdout.write(packet * 200)
            print(json.dumps({"id":call["id"],"result":{}}),flush=True)
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "test"], harness: .codex))
        let state = ThreadViewState()
        state.turnID = "active"
        store.threadStates[session.id] = state
        store.selected = session
        var count = 0
        peer.onMessage = { packet, time in
            store.receive(packet, from: .codex, at: time)
            count += 1
        }
        try peer.launch()
        defer { peer.shutdown() }
        reportFootprint("before burst")
        let start = ContinuousClock.now
        _ = try await peer.request("burst")
        print("PERF received \(count) events in \(ContinuousClock.now - start)")
        XCTAssertEqual(count, 30_000)
        XCTAssertEqual(state.items.last?.text.utf8.count, 120_000)
        reportFootprint("after burst")
    }
}

extension WorkspacePerformanceTests {
    func testStreamingLongParagraph() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        var text = String(repeating: "A single paragraph with **markup** but no breaks. ", count: 2000)
        let start = ContinuousClock.now
        var bytes = 0
        for _ in 0..<300 {
            text.append(" next")
            bytes += TranscriptPresentation.assistantText(text, streaming: true).utf8.count
        }
        XCTAssertGreaterThan(bytes, 28_000_000)
        print("PERF present 300 updates to a long paragraph in \(ContinuousClock.now - start)")
    }
}
