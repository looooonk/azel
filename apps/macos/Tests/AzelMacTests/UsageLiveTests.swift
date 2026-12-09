import XCTest
@testable import AzelMac

/// Opt-in checks of usage limits read from the live harnesses, around a short live turn.
@MainActor
final class UsageLiveTests: XCTestCase {
    func testUsageLimitsAroundATurnOnCodex() async throws { try await limits(.codex) }
    func testUsageAndModelLimitsAroundATurnOnClaudeCode() async throws { try await limits(.claude) }
    func testEachGroupOfLimitsAroundATurnOnAntigravity() async throws { try await limits(.antigravity) }

    /// The main limits and Claude's model limits or Antigravity's other groups arrive, outlast a turn's usage updates,
    /// and read again.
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
        // Antigravity's first read is empty while `agy usage` runs; then each group arrives the same way.
        await store.fetchUsage(peer, version: store.refreshVersion)
        try await until("usage arrives") {
            store.usage[harness]?.remaining != nil && (harness == .codex || store.usage[harness]?.models.isEmpty == false)
        }
        try check(store.usage[harness], harness, "first read")

        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { model in
            switch harness {
            case .codex: model.id == "gpt-6-luna"
            case .claude: model.name.contains("Haiku") && model.name.contains("5.5")
            case .antigravity: model.id == "gemini-4-hydrogen"
            }
        })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.draft = "Reply with just the word cobalt. No tools."
        store.send()
        try await until("turn finishes") { store.selected != nil && !store.sending && !store.busy }
        let session = try XCTUnwrap(store.selected)
        XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.localizedCaseInsensitiveContains("cobalt") })
        try check(store.usage[harness], harness, "after the turn")

        // Claude Code answers this read from the chat's own process, Antigravity from the read its turn started.
        await store.fetchUsage(peer, version: store.refreshVersion)
        let usage = try check(store.usage[harness], harness, "second read")
        if harness.bridged { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        let models = usage.models.compactMap { limit in limit.secondary.map { "\(limit.title($0)) \($0.remaining)% left" } }
        print("Live usage passed \(harness.title), \(model.name): \(usage.remaining ?? -1)% left overall; \(models)")
    }

    /// Checks the limits a harness reported: main limits always, with Claude's weekly Fable limit or Antigravity's
    /// other groups beside them.
    @discardableResult
    private func check(_ usage: AccountUsage?, _ harness: Harness, _ stage: String) throws -> AccountUsage {
        let usage = try XCTUnwrap(usage, stage)
        XCTAssertNotNil(usage.remaining, stage)
        switch harness {
        case .codex:
            XCTAssertEqual(usage.models, [], "\(stage): Codex's model-specific quotas aren't shown.")
            return usage
        case .antigravity:
            let main = try XCTUnwrap(usage.secondary, "\(stage): Antigravity reports a weekly limit.")
            XCTAssertEqual(usage.name, "Gemini", stage)
            XCTAssertEqual(usage.title(main, for: harness, default: ""), "Gemini weekly limit", stage)
            let other = try XCTUnwrap(usage.models.first { $0.name == "Claude and GPT" }, "\(stage): Antigravity lists its other group.")
            XCTAssertEqual(other.secondary.map(other.title), "Claude and GPT weekly limit", stage)
            XCTAssertFalse(usage.models.contains { $0.id == harness.limitID }, stage)
            return usage
        case .claude:
            break
        }
        let fable = try XCTUnwrap(usage.models.first { $0.name == "Fable" }, "\(stage): this account reports a weekly Fable limit.")
        let weekly = try XCTUnwrap(fable.secondary, stage)
        XCTAssertEqual(fable.title(weekly), "Fable weekly limit", stage)
        XCTAssertNotNil(weekly.reset, stage)
        XCTAssertFalse(usage.models.contains { $0.id == harness.limitID }, stage)
        return usage
    }
}
