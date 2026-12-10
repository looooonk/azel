import Charts
import SwiftUI
import XCTest
@testable import AzelMac

extension StatisticsTests {
    func testChartRoundsStackedTotalsAndPromotesAtUnitBoundaries() {
        func label(_ first: Int64, _ second: Int64 = 0) -> String {
            TokenSummary.Bucket(day: Date(), tokens: [.codex: first, .claude: second]).tokenLabel
        }
        XCTAssertEqual(label(123_410_000, 50_000), "123.5 million tokens")
        XCTAssertEqual(label(850_000_000, 400_000_000), "1.3 billion tokens")
        XCTAssertEqual(label(999_949_999), "999.9 million tokens")
        XCTAssertEqual(label(999_950_000), "1.0 billion tokens")
        XCTAssertEqual(label(999_950), "1.0 million tokens")
        XCTAssertEqual(label(45_600), "45.6 thousand tokens")
        XCTAssertEqual(label(17), "17 tokens")
    }
}

@Observable private final class TestChartPointer {
    var point = CGPoint.zero
}

extension FilePreviewTests {
    func testChartTooltipTracksThePointerAndShowsTheHoveredBarTotal() async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let records = [
            DailyTokens(day: yesterday, harness: .claude, model: "Test", tokens: 1_234_567_890),
            DailyTokens(day: today, harness: .codex, model: "Test", tokens: 123_456_789)
        ]
        let report = TokenSummary(records, period: .all, anchor: today, now: today)
        let size = CGSize(width: 560, height: 240)
        let pointer = TestChartPointer()
        let chart = Chart(report.buckets) { bucket in
            BarMark(x: .value("Date", bucket.day, unit: report.bucketUnit),
                    y: .value("Tokens", bucket.tokens.values.reduce(0, +)))
        }
        .chartOverlay { proxy in StatisticsBarTooltip(proxy: proxy, summary: report, pointer: pointer.point) }
        .frame(width: size.width - 48, height: 132)
        .frame(width: size.width, height: size.height).hintHost()
        let window = window(chart, size: size)
        defer { window.orderOut(nil) }
        try await settle(window)

        func check(_ date: Date, _ count: String, at point: CGPoint) async throws {
            pointer.point = CGPoint(x: point.x - 24, y: (size.height + 132) / 2 - point.y)
            _ = try await renderedCenter(count + " tokens", in: window, snapshot: "statistics-chart-hover")
            let day = date.formatted(date: .abbreviated, time: .omitted)
            let tip = try XCTUnwrap(visibleText(in: window).first { $0.0.contains(day) && $0.0.contains(count) }?.1)
            XCTAssertEqual(tip.x, point.x, accuracy: 5)
            XCTAssertGreaterThan(tip.y, point.y)
            XCTAssertLessThan(tip.y - point.y, 32)
        }
        try await check(yesterday, "1.2 billion", at: CGPoint(x: 150, y: 105))
        try await check(yesterday, "1.2 billion", at: CGPoint(x: 190, y: 140))
        try await check(today, "123.5 million", at: CGPoint(x: 385, y: 83))
        pointer.point = CGPoint(x: -1, y: -1)
        try await settle(window)
        XCTAssertTrue(try visibleText(in: window, matching: "tokens").isEmpty)
    }
}
