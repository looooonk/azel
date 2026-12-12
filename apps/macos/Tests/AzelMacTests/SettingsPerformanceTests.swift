import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class SettingsPerformanceTests: XCTestCase {
    func testSavedChatSettings() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("chat-settings.json")
        let standard = ChatSettings(ComposerChoices(harness: .codex, permission: "Ask for approval", model: "example",
                                                    effort: "high", fastTier: nil))
        var changed = standard
        changed.planMode = true
        for size in [150, 4_000] {
            var entries: [String: ChatSettings] = [:]
            for index in 0..<size { entries["codex/thread-\(index)"] = standard }
            try JSONEncoder().encode(entries).write(to: file)
            let start = ContinuousClock.now
            let settings = ChatSettingsStore(file: file)
            let created = ContinuousClock.now
            var largestGap = created - start
            var last = created
            var completed = false
            let operation = Task {
                let old = await settings.settings(for: "codex/thread-0")
                XCTAssertEqual(old, standard)
                try await settings.save(changed, for: "codex/thread-0")
                completed = true
            }
            while !completed, ContinuousClock.now - start < .seconds(5) {
                try await Task.sleep(for: .milliseconds(1), tolerance: .zero)
                let now = ContinuousClock.now
                largestGap = max(largestGap, now - last)
                last = now
            }
            try await operation.value
            print("PERF settings \(size) creation \(created - start), max UI gap \(largestGap), loaded and saved \(last - start)")
            let restored = await ChatSettingsStore(file: file).settings(for: "codex/thread-0")
            XCTAssertEqual(restored, changed)
        }
    }
}
