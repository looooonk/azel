import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class StatisticsTests: XCTestCase {
    func testModelEffortsCombineWithoutMergingVersionsOrHarnesses() {
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        let models: [(Harness, String)] = [
            (.antigravity, "gemini-4-neon-xhigh"), (.antigravity, "Gemini 4 Neon (High)"),
            (.antigravity, "gemini-4-neon"), (.antigravity, "gemini-4-hydrogen-low"),
            (.codex, "gpt-6.2-astra"), (.codex, "GPT-6.2 Astra Ultra"),
            (.codex, "gpt-5.1-codex-max"), (.codex, "gpt-5.1-codex"),
            (.codex, "o3-mini"), (.codex, "o3-mini-high"),
            (.claude, "claude-opus-5-5"), (.claude, "claude-opus-5-5-max"),
            (.claude, "claude-opus-5-2"), (.antigravity, "claude-opus-5-5-high")
        ]
        let records = models.map { DailyTokens(day: today, harness: $0.0, model: $0.1, tokens: 10) }
        let summary = TokenSummary(records, period: .week, anchor: today, now: now)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: summary.models), [
            .init(harness: .antigravity, name: "Gemini 4 Neon"): 30,
            .init(harness: .antigravity, name: "Gemini 4 Hydrogen"): 10,
            .init(harness: .codex, name: "GPT-6.2 Astra"): 20,
            .init(harness: .codex, name: "GPT-5.1 Codex Max"): 10,
            .init(harness: .codex, name: "GPT-5.1 Codex"): 10,
            .init(harness: .codex, name: "o3-mini"): 20,
            .init(harness: .claude, name: "Claude Opus 5.5"): 20,
            .init(harness: .claude, name: "Claude Opus 5.2"): 10,
            .init(harness: .antigravity, name: "Claude Opus 5.5"): 10
        ])
        XCTAssertEqual(summary.models.map(\.value).reduce(0, +), summary.total)
    }

    func testWeekAndMonthBoundariesAndAverageAcrossADaylightSavingChange() throws {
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
        XCTAssertEqual(report(.all, day(11, 2)).days, 4)
        XCTAssertEqual(report(.all, day(11, 2)).total, 60)
    }
}

extension FilePreviewTests {
    func testVisibleStatisticsRefreshesWithoutInteraction() async throws {
        let server = #"""
        import datetime, json, sys
        reads = {}
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            result = {}
            if message["method"] == "statistics/read":
                harness = message["params"]["harness"]
                reads[harness] = min(2, reads.get(harness, 0) + 1)
                result = {"rows": [{"day": str(datetime.date.today()), "model": "test", "tokens": 1000 * reads[harness]}]}
            print(json.dumps({"id": message["id"], "result": result}), flush=True)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", server])
        }
        let view = StatisticsSettings(refreshInterval: .milliseconds(250)).environment(store).environment(\.scenePhase, .active)
        let window = window(view.padding(24), size: CGSize(width: 680, height: 680))
        defer { window.contentView = nil; window.orderOut(nil); store.shutdown() }
        _ = try await renderedCenter("6K", in: window)
        XCTAssertEqual(store.statistics.records.map(\.tokens), [2000, 2000, 2000])
    }

    func testStatisticsShowsTheSameTotalsInTheChartAndBreakdowns() async throws {
        let history = StatisticsHistory()
        let today = Calendar.current.startOfDay(for: Date())
        for n in 0..<8 {
            let date = Calendar.current.date(byAdding: .day, value: -n, to: today)!
            history.records += [
                DailyTokens(day: date, harness: .codex, model: "gpt-6.2-astra", tokens: 1000 * Int64(n + 1)),
                DailyTokens(day: date, harness: .claude, model: "claude-opus-5-5", tokens: 3200),
                DailyTokens(day: date, harness: .antigravity, model: n.isMultiple(of: 2) ? "gemini-4-neon-xhigh" : "gemini-4-neon-low", tokens: 800),
            ]
        }
        var dark = ChromeTheme.standard(.dark)
        dark.accent = "#ee66bb"
        var theme = ThemeRuntime.Snapshot.standard
        theme.dark = ThemePalette(theme: dark, variant: .dark)
        let view = StatisticsReport(history: history).padding(24).environment(\.themeSnapshot, theme)
        let window = window(view, size: CGSize(width: 680, height: 680), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "statistics-all-time").map(\.0).joined(separator: " ")
        for label in ["Total tokens", "68K", "Daily average", "By harness", "Per day", "By model", "GPT-6.2 Astra", "Claude Opus 5.5", "Gemini 4 Neon"] {
            XCTAssertTrue(labels.contains(label), "\(label) missing from \(labels)")
        }
        let selector = try center("All time", in: window)
        XCTAssertGreaterThan(selector.x, window.frame.width * 0.85)
        XCTAssertLessThan(selector.y, try center("68K", in: window).y)
        XCTAssertGreaterThan(selector.y, try center("By harness", in: window).y)
        try click(try center("Month", in: window), in: window)
        let title = today.formatted(.dateTime.month(.wide).year())
        let month = try await renderedCenter(title, in: window, snapshot: "statistics-month")
        let week = try center("Week", in: window)
        XCTAssertLessThan(month.x, week.x)
        XCTAssertEqual(month.y, week.y, accuracy: 3)
        try click(week, in: window)
        try await settle(window)
        try sendKey(124, "\u{f703}", to: window)
        _ = try await renderedCenter(title, in: window)
    }
}
