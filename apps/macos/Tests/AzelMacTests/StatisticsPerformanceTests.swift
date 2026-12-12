import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class StatisticsPerformanceTests: XCTestCase {
    func testPopulatingDailyUsage() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let script = #"""
        import datetime, json, sys
        today = datetime.date.today()
        rows = [{"day": str(today - datetime.timedelta(days=i)), "model": f"model-{j}", "tokens": 1250}
                for i in range(365) for j in range(8)]
        for line in sys.stdin:
            message = json.loads(line)
            if "id" in message:
                result = {"rows":rows} if message["method"] == "statistics/read" else {}
                print(json.dumps({"id":message["id"], "result":result}), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        _ = try await store.connect(.claude)
        let history = store.statistics
        let start = ContinuousClock.now
        var last = start
        var longest = Duration.zero
        let read = Task { await history.refresh(store: store) }
        while !history.hasLoaded && ContinuousClock.now - start < .seconds(10) {
            try await Task.sleep(for: .milliseconds(1), tolerance: .zero)
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        await read.value
        XCTAssertEqual(history.records.count, Harness.allCases.count * 365 * 8)
        let loaded = ContinuousClock.now
        let today = Date()
        for _ in 0..<8 {
            let report = history.summary(period: .all, anchor: nil, now: today)
            XCTAssertEqual(report.total, Int64(history.records.count) * 1250)
        }
        print("PERF statistics read \(loaded - start), longest gap \(longest), eight summaries \(ContinuousClock.now - loaded)")
    }
}
