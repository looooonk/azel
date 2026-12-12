import XCTest
@testable import AzelMac

final class SourcesPerformanceTests: XCTestCase {
    func testOrderingSources() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let names = (0..<1_200).map { "Sources/Module\($0 % 15)/Reader\($0).swift" }
        var sources = ConversationSources()
        sources.record(["id": "source", "type": "webSearch",
                        "results": names.map { ["url": "https://example.org/\($0)?test=1"] }])
        sources.record(["id": "files", "type": "commandExecution",
                        "commandActions": names.map { ["type": "read", "path": $0] }], cwd: "/workspace")
        XCTAssertEqual(sources.providers.count, 2)
        for group in sources.sortedProviders {
            var times = [Duration]()
            for _ in 0..<5 {
                let start = ContinuousClock.now
                let ordered = group.sortedLinks
                times.append(ContinuousClock.now - start)
                XCTAssertEqual(ordered.count, names.count)
                XCTAssertEqual(ordered.first?.url.lastPathComponent, "Reader0.swift")
            }
            print("PERF sorting 1,200 \(group.name) links median \(times.sorted()[2])")
        }
    }
}
