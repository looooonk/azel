import XCTest
@testable import AzelMac

@MainActor
final class OutputRateLiveTests: XCTestCase {
    func testCodex() async throws { try await measure(.codex, model: "gpt-6-luna") }
    func testClaude() async throws { try await measure(.claude, model: "claude-haiku-5-5") }
    func testAntigravity() async throws { try await measure(.antigravity, model: "gemini-4-hydrogen") }

    private func measure(_ harness: Harness, model: String) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_TPS"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-rate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = TurnSpeedHistory(directory: folder.appendingPathComponent("timings"))
        let store = DesktopStore(turnSpeedHistory: cache)
        defer { store.shutdown() }
        store.started = true
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        store.chooseModel(try XCTUnwrap(store.models.first { $0.id == model || (harness == .claude && $0.name.contains("Haiku") && $0.name.contains("5.5")) }).id)
        store.effort = "medium"
        store.permission = "Full Access"
        var samples = Set<Int>()
        var sawWait = false
        let receiver = peer.onMessage
        peer.onMessage = { packet, time in
            await receiver?(packet, time)
            if let value = store.liveOutputRate { samples.insert(value) }
            if store.activeLabel == "Waiting for tool results" { sawWait = true }
        }
        store.draft = "Write two sentences about the sky, run the shell command sleep 2 once, then write 160 words about clouds."
        store.send()
        let deadline = ContinuousClock.now + .seconds(150)
        while store.selected == nil || store.sending || store.busy {
            if let notice = store.notice { throw DesktopError(notice) }
            guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("The turn timed out.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        let session = try XCTUnwrap(store.selected)
        let summary = try XCTUnwrap(store.messages.last?.text)
        if harness.bridged { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        let read = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        let history = try XCTUnwrap(read["thread"] as? JSONObject)
        let restored = ThreadHistory(history, speeds: cache.records(for: session.id))
        XCTAssertEqual(restored.items.last?.text.components(separatedBy: " · ").last,
                       summary.components(separatedBy: " · ").last, "Opening the saved chat restores its measured rate.")
        XCTAssertTrue(sawWait)
        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(summary.contains(" tok/s"), summary)
        print("\(harness.title) · \(samples.count) live rates · \(summary)")
    }
}
