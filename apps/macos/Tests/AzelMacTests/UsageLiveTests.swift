import XCTest
@testable import AzelMac

/// Opt-in checks of usage limits read from the live harnesses, around a short live turn.
@MainActor
final class UsageLiveTests: XCTestCase {
    func testUsageLimitsAroundATurnOnCodex() async throws { try await limits(.codex) }
    func testUsageAndModelLimitsAroundATurnOnClaudeCode() async throws { try await limits(.claude) }

    /// The overall limits and Claude's model limits arrive, outlast a turn's usage updates, and read again.
    private func limits(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        func until(_ label: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(150))
            while !condition() {
                if let notice = store.notice { throw DesktopError("\(label): \(notice)") }
                guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Timed out: \(label)") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        // With no Claude Code process running, the first read can come back empty while a short-lived
        // process reads the limits. They then arrive as events: the overall limits, then each model's.
        await store.fetchUsage(peer, version: store.refreshVersion)
        try await until("usage arrives") {
            store.usage[harness]?.remaining != nil && (harness == .codex || store.usage[harness]?.models.isEmpty == false)
        }
        try check(store.usage[harness], harness, "first read")

        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : ($0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.draft = "Reply with just the word cobalt. No tools."
        store.send()
        try await until("turn finishes") { store.selected != nil && !store.sending && !store.busy }
        let session = try XCTUnwrap(store.selected)
        XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.localizedCaseInsensitiveContains("cobalt") })
        try check(store.usage[harness], harness, "after the turn")

        // Claude Code answers this read from the chat's own process.
        await store.fetchUsage(peer, version: store.refreshVersion)
        let usage = try check(store.usage[harness], harness, "second read")
        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        let models = usage.models.compactMap { limit in limit.secondary.map { "\(limit.title($0)) \($0.remaining)% left" } }
        print("Live usage passed \(harness.title), \(model.name): \(usage.remaining ?? -1)% left overall; \(models)")
    }

    /// Checks the limits a harness reported: overall limits always, and Claude's weekly Fable limit beside them.
    @discardableResult
    private func check(_ usage: AccountUsage?, _ harness: Harness, _ stage: String) throws -> AccountUsage {
        let usage = try XCTUnwrap(usage, stage)
        XCTAssertNotNil(usage.remaining, stage)
        guard harness == .claude else {
            XCTAssertEqual(usage.models, [], "\(stage): Codex's model-specific quotas aren't shown.")
            return usage
        }
        let fable = try XCTUnwrap(usage.models.first { $0.name == "Fable" }, "\(stage): this account reports a weekly Fable limit.")
        let weekly = try XCTUnwrap(fable.secondary, stage)
        XCTAssertEqual(fable.title(weekly), "Fable weekly limit", stage)
        XCTAssertNotNil(weekly.reset, stage)
        XCTAssertFalse(usage.models.contains { $0.id == harness.limitID }, stage)
        return usage
    }
}
