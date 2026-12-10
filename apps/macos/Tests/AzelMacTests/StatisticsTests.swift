import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class StatisticsTests: XCTestCase {
    func testWeekMonthAndDayBoundariesAndAverageAcrossADaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        calendar.firstWeekday = 2
        func day(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
        }
        let records = [
            DailyTokens(day: day(10, 31), harness: .codex, model: "First", tokens: 10),
            DailyTokens(day: day(11, 1), harness: .claude, model: "Second", tokens: 20),
            DailyTokens(day: day(11, 2), harness: .codex, model: "First", tokens: 30),
        ]
        func report(_ period: StatisticsPeriod, _ anchor: Date) -> TokenSummary {
            TokenSummary(records, period: period, anchor: anchor, now: day(11, 3), calendar: calendar)
        }
        let week = report(.week, day(11, 1))
        XCTAssertEqual(week.total, 30)
        XCTAssertEqual(week.days, 7)
        XCTAssertEqual(week.buckets.last?.tokens, [.claude: 20])
        let month = report(.month, day(11, 1))
        XCTAssertEqual(month.days, 3)
        XCTAssertEqual(month.total, 50)
        XCTAssertEqual(month.dailyAverage(month.harnesses[.codex] ?? 0), 10)
        XCTAssertEqual(month.models.map(\.value), [30, 20])
        XCTAssertEqual(report(.day, day(11, 2)).total, 30)
        XCTAssertEqual(report(.all, day(11, 2)).days, 4)
        XCTAssertEqual(report(.all, day(11, 2)).total, 60)
    }
}

extension FilePreviewTests {
    func testStatisticsShowsTheSameTotalsInTheChartAndBreakdowns() async throws {
        let history = StatisticsHistory()
        let today = Calendar.current.startOfDay(for: Date())
        for n in 0..<8 {
            let date = Calendar.current.date(byAdding: .day, value: -n, to: today)!
            history.records += [
                DailyTokens(day: date, harness: .codex, model: "GPT-6 Luna", tokens: 1000 * Int64(n + 1)),
                DailyTokens(day: date, harness: .claude, model: "Claude Haiku", tokens: 3200),
                DailyTokens(day: date, harness: .antigravity, model: "Gemini", tokens: 800),
            ]
        }
        let window = window(StatisticsReport(history: history, refresh: {}).padding(24),
                            size: CGSize(width: 680, height: 680), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "statistics-all-time").map(\.0).joined(separator: " ")
        for label in ["Total tokens", "68K", "Daily average", "By harness", "Per day", "By model", "GPT-6 Luna", "Claude Haiku", "Gemini"] {
            XCTAssertTrue(labels.contains(label), "\(label) missing from \(labels)")
        }
        try click(try center("Day", in: window), in: window)
        try await settle(window)
        let daily = try visibleText(in: window).map(\.0).joined(separator: " ")
        XCTAssertTrue(daily.contains("5K"), daily)
        try sendKey(124, "\u{f703}", to: window)
        _ = try await renderedCenter("Daily average", in: window)
    }
}
