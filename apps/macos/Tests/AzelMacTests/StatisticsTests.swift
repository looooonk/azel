import AppKit
import Charts
import SwiftUI
import XCTest
@testable import AzelMac

final class StatisticsTests: XCTestCase {
    func testStatisticsPeriodTitleSnapshot() throws {
        let calendar = Calendar(identifier: .gregorian)
        let locale = Locale(identifier: "en_US")
        let samples: [(StatisticsPeriod, Int, Int)] = [
            (.month, 5, 1), (.month, 9, 1), (.month, 12, 1),
            (.week, 12, 6), (.week, 9, 27), (.week, 12, 27)
        ]
        let titles = try samples.map { period, month, day in
            let start = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: month, day: day)))
            let end = try XCTUnwrap(calendar.date(byAdding: period == .month ? .month : .day,
                                                 value: period == .month ? 1 : 7, to: start))
            let title = period.title(for: DateInterval(start: start, end: end), locale: locale)
            return title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let snapshot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Snapshots/desktop_ui__statistics_periods.snap")
        let expected = try String(contentsOf: snapshot, encoding: .utf8).components(separatedBy: "\n---\n").last
        XCTAssertEqual(titles.joined(separator: "\n") + "\n", expected)
    }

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
        var plotCenter: CGFloat = 0
        let view = StatisticsReport(history: history)
            .chartPlotStyle { plot in
                plot.onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("report")).midX } action: { plotCenter = $0 }
            }
            .padding(24).coordinateSpace(name: "report").environment(\.themeSnapshot, theme)
        let window = window(view, size: CGSize(width: 680, height: 680), acceptsKeys: true, backingScale: 2)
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
        let interval = try XCTUnwrap(Calendar.current.dateInterval(of: .month, for: today))
        let title = StatisticsPeriod.month.title(for: interval)
        let month = try await renderedCenter(title, in: window, snapshot: "statistics-month")
        let week = try center("Week", in: window)
        XCTAssertEqual(try titleCenter(near: month, in: window), plotCenter, accuracy: 3)
        XCTAssertEqual(month.y, week.y, accuracy: 3)
        try click(week, in: window)
        let weekInterval = try XCTUnwrap(Calendar.current.dateInterval(of: .weekOfYear, for: today))
        let weekTitle = StatisticsPeriod.week.title(for: weekInterval)
        _ = try await renderedCenter(String(weekTitle.prefix(4)), in: window, snapshot: "statistics-week")
        try await settle(window)
        try sendKey(124, "\u{f703}", to: window)
        _ = try await renderedCenter(title, in: window)

        let narrow = self.window(view, size: CGSize(width: 400, height: 740), acceptsKeys: true, backingScale: 2)
        defer { narrow.orderOut(nil) }
        try click(try await renderedCenter("Month", in: narrow), in: narrow)
        let narrowTitle = try await renderedCenter(title, in: narrow, snapshot: "statistics-month-narrow")
        XCTAssertEqual(try titleCenter(near: narrowTitle, in: narrow), plotCenter, accuracy: 3)
        // The title appears in place, while the buttons whose selection
        // changed animate down to the selector's new row with it.
        let narrowMonth = try await renderedCenter("Month", in: narrow)
        XCTAssertGreaterThan(narrowTitle.y, narrowMonth.y + 20)
    }

    /// Vision can group either chevron with the month. Use it to locate the
    /// title, then measure the actual text between the gaps on either side.
    private func titleCenter(near point: CGPoint, in window: NSWindow) throws -> CGFloat {
        let host = try XCTUnwrap(window.contentView)
        let image = try bitmap(in: window)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let local = host.convert(point, from: nil)
        let midX = Int(local.x * scale)
        let midY = Int((host.isFlipped ? local.y : host.bounds.height - local.y) * scale)
        let rows = max(0, midY - Int(7 * scale))..<min(image.pixelsHigh, midY + Int(7 * scale))

        func edge(toward step: Int) throws -> Int {
            var last: Int?
            // A word space is narrower than the 14 pt gap before a chevron.
            let gap = Int(10 * scale)
            for x in stride(from: midX, to: step < 0 ? -1 : image.pixelsWide, by: step) {
                if abs(x - (last ?? midX)) > gap { break }
                if rows.contains(where: { (image.colorAt(x: x, y: $0)?.brightnessComponent ?? 0) > 0.5 }) {
                    last = x
                }
            }
            return try XCTUnwrap(last, "Missing title text near \(point)")
        }

        return try CGFloat(edge(toward: -1) + edge(toward: 1) + 1) / (2 * scale)
    }

    func testExpandingModelsKeepsStatisticsInPlaceWithALegacyScroller() async throws {
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: try directory())
        store.statistics.records = (1...14).map {
            DailyTokens(day: Date(), harness: .codex, model: "Model \($0)", tokens: 1_000)
        }
        for width in [600, 900] {
            let page = SettingsDetail(page: .statistics).environment(store).environment(prefs)
                .environment(DesktopNavigation()).environment(\.scenePhase, .inactive)
            let window = window(page, size: CGSize(width: width, height: 885), acceptsKeys: true)
            defer { window.orderOut(nil) }
            try await settle(window)
            let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSScrollView }.first)
            scroll.scrollerStyle = .legacy
            let expand = try await renderedCenter("Show all 14 models", in: window)
            XCTAssertTrue(try XCTUnwrap(scroll.verticalScroller).isHidden)
            let heading = try center("Total tokens", in: window)
            let selector = try center("All time", in: window)
            try click(expand, in: window)
            _ = try await renderedCenter("Model 2", in: window)
            XCTAssertFalse(try XCTUnwrap(scroll.verticalScroller).isHidden)
            // Vision's normalized coordinates can round one point to 1.000002.
            XCTAssertEqual(try center("Total tokens", in: window).x, heading.x, accuracy: 1.001)
            XCTAssertEqual(try center("All time", in: window).x, selector.x, accuracy: 1.001)
        }
    }
}

extension StatisticsTests {
    @MainActor
    func testCachedReportFollowsNewDataPeriodMidnightAndCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        calendar.firstWeekday = 2
        func day(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
        }
        let history = StatisticsHistory()
        history.records = [
            DailyTokens(day: day(10, 31), harness: .codex, model: "First", tokens: 1),
            DailyTokens(day: day(11, 1), harness: .claude, model: "Second", tokens: 9)
        ]
        func summary(_ period: StatisticsPeriod, _ now: Date, _ anchor: Date? = nil) -> TokenSummary {
            history.summary(period: period, anchor: anchor, now: now, calendar: calendar)
        }
        XCTAssertEqual(summary(.all, day(10, 31)).total, 1)
        XCTAssertEqual(summary(.all, day(10, 31).addingTimeInterval(60)).total, 1)
        XCTAssertEqual(summary(.all, day(11, 1)).total, 10)
        XCTAssertEqual(summary(.month, day(11, 1)).total, 9)
        XCTAssertEqual(summary(.month, day(11, 1), day(10, 31)).total, 1)
        XCTAssertEqual(summary(.week, day(11, 1)).total, 10)
        calendar.firstWeekday = 1
        XCTAssertEqual(summary(.week, day(11, 1)).total, 9)
        history.records.removeLast()
        XCTAssertEqual(summary(.week, day(11, 1)).total, 0)
    }

    func testTokenCountsAtIntegerBoundaryDoNotWrapOrTrap() {
        let today = Calendar.current.startOfDay(for: .now)
        let records = [
            DailyTokens(day: today, harness: .codex, model: "One", tokens: .max),
            DailyTokens(day: today, harness: .codex, model: "One", tokens: 1),
            DailyTokens(day: today, harness: .claude, model: "Two", tokens: 2)
        ]
        let report = TokenSummary(records, period: .all, anchor: today, now: today)
        XCTAssertEqual(report.total, .max)
        XCTAssertEqual(report.dailyAverage(report.total), .max)
        XCTAssertEqual(report.harnesses[.codex], .max)
        XCTAssertEqual(report.buckets.first?.totalTokens, .max)
        XCTAssertEqual(report.models.first?.value, .max)
    }
}

extension FilePreviewTests {
    func testStatisticsRestoresBeforeRefreshAndRetainsOnlyFailedHarnessTotals() async throws {
        let file = try directory().appendingPathComponent("daily.json")
        try Data("incomplete".utf8).write(to: file)
        let server = #"""
        import json, sys, time
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            reply = {"id": message["id"], "result": {}}
            if message["method"] == "statistics/read":
                harness = message["params"]["harness"]
                if sys.argv[1] == "refresh" and harness == "claude":
                    time.sleep(0.2)
                    reply = {"id": message["id"], "error": {"code": -1, "message": "offline"}}
                else:
                    tokens = 1000 if sys.argv[1] == "first" else 2000
                    rows = [{"day": "2026-01-01", "model": "test", "tokens": tokens}]
                    if sys.argv[1] == "refresh" and harness == "antigravity":
                        rows = []
                    reply["result"] = {"rows": rows}
            print(json.dumps(reply), flush=True)
        """#
        func launch(_ phase: String) -> DesktopStore {
            DesktopStore(makePeer: { harness in
                RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", server, phase])
            }, statisticsFile: file)
        }
        let first = launch("first")
        defer { first.shutdown() }
        await first.statistics.prepare(store: first)
        XCTAssertEqual(first.statistics.records.map(\.tokens), [1000, 1000, 1000])

        let second = launch("refresh")
        defer { second.shutdown() }
        await second.statistics.prepare(store: second)
        XCTAssertTrue(second.peers.isEmpty, "Restoring the chart must not wait for a helper process")
        XCTAssertTrue(second.statistics.hasLoaded)
        XCTAssertEqual(second.statistics.records.map(\.harness), Harness.allCases)
        let refresh = Task { await second.statistics.refresh(store: second) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !second.statistics.loading && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(second.statistics.loading)
        XCTAssertEqual(second.statistics.records.map(\.tokens), [1000, 1000, 1000])
        await refresh.value
        XCTAssertEqual(second.statistics.records.map(\.harness), [.codex, .claude])
        XCTAssertEqual(second.statistics.records.map(\.tokens), [2000, 1000])
        XCTAssertTrue(second.statistics.unavailable.isEmpty)
        XCTAssertTrue(second.statistics.issues.first?.contains("saved totals") == true)
        let saved = await StatisticsCache.read(from: file)
        XCTAssertEqual(saved?.reports[.antigravity]?.rows, [])
        XCTAssertEqual(saved?.reports[.claude]?.rows.first?.tokens, 1000)
        XCTAssertEqual(saved?.reports[.codex]?.rows.first?.tokens, 2000)
    }
}
