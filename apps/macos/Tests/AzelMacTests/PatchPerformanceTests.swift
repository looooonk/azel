import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePerformanceTests {
    func testParsingLargePatch() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let count = 50_000
        let patch = "@@ -1,\(count) +1,\(count) @@\n"
            + String(repeating: "-    let previous = entries.last?.description ?? \"résumé\"\r\n", count: count)
            + String(repeating: "+    let current = entries.first?.description ?? \"東京\"\n", count: count)
        for split in [false, true] {
            let start = ContinuousClock.now
            let rows = PatchLines(patch, split: split).rows
            print("PERF parsed \(count * 2) patch lines, split \(split) in \(ContinuousClock.now - start)")
            XCTAssertEqual(rows.count, split ? count : count * 2)
        }
    }
}

extension FilePreviewTests {
    /// Measure both the first readable view and the arrival of syntax colors.
    func testOpeningLongDiff() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let count = 2_500
        let split = env["AZEL_PERF_SPLIT"] != "0"
        let before = (1...count).map { "-    let value\($0) = calculate(\($0), scale: 1)" }
        let after = (1...count).map { "+    let value\($0) = calculate(\($0), scale: 2)" }
        let patch = (["@@ -1,\(count) +1,\(count) @@"] + before + after).joined(separator: "\n")
        let view = ScrollView { PatchPreview(patch: patch, split: split, fileExtension: "swift") }
        let start = ContinuousClock.now
        let window = window(view, size: CGSize(width: 980, height: 690))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        var first: Duration?
        var last = start
        var longest = Duration.zero
        repeat {
            try await settle(window, 0.005)
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
            let blocks = descendants(of: host).compactMap { $0 as? DocumentTextView }
            guard let view = blocks.first(where: { $0.string.hasPrefix("    let value1 = ") && !$0.visibleRect.isEmpty }),
                  let storage = view.textStorage else { continue }
            if first == nil { first = now - start }
            let keyword = storage.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor
            let space = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            guard let keyword, keyword != space else { continue }
            let visible = try XCTUnwrap(first)
            print("PERF \(count * 2) patch lines, split \(split), readable \(visible), colored \(now - start), longest gap \(longest)")
            XCTAssertTrue(blocks.contains { $0.string.hasSuffix("    let value\(count) = calculate(\(count), scale: 2)") })
            return
        } while ContinuousClock.now < start + .seconds(15)
        XCTFail("The split or unified diff did not show its highlighted source")
    }
}
