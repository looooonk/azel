import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class LimitHistoryTests: XCTestCase {
    private static let hour: TimeInterval = 3_600
    private static let start = Date(timeIntervalSince1970: 1_797_000_000)
    private static func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * hour) }

    private func file() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("usage/limits-v1.json")
    }

    /// A five-hour limit's readings, as (hours, percentage left, hours until the reset time).
    private func series(_ readings: [(Double, Int, Double?)], minutes: Int? = 300) -> LimitSeries {
        var series = LimitSeries(minutes: minutes)
        for (time, remaining, reset) in readings {
            series.append(LimitReading(time: Self.at(time), remaining: remaining, reset: reset.map(Self.at)))
        }
        return series
    }

    private func corners(_ line: [LimitPoint]) -> [[Double]] {
        line.map { [$0.time.timeIntervalSince(Self.start) / Self.hour, $0.remaining] }
    }

    private func usage(_ left: Int, resets: Date, minutes: Int = 10_080, slot: String = "secondary") -> AccountUsage {
        AccountUsage([slot: ["usedPercent": 100 - left, "windowDurationMins": minutes, "resetsAt": resets.timeIntervalSince1970] as JSONObject])
    }

    func testReadingsKeepOnlyTheEndsOfEachPercentage() {
        var limit = series([(0, 80, 5), (0.1, 80, 5.001), (0.2, 80, 5), (0.3, 79, 5), (0.2, 90, 5)])
        XCTAssertEqual(limit.readings.map(\.remaining), [80, 80, 79], "A late reading can't rewrite the past.")
        XCTAssertEqual(limit.readings[1].time, Self.at(0.2))

        limit.merge([LimitReading(time: Self.at(-1), remaining: 85, reset: Self.at(5)),
                     LimitReading(time: Self.at(0.25), remaining: 80, reset: Self.at(5))])
        XCTAssertEqual(limit.readings.map(\.remaining), [85, 80, 80, 79])
        XCTAssertEqual(limit.readings[2].time, Self.at(0.25))

        // The same percentage in the next window is a new reading. An untouched window's reset time keeps moving.
        XCTAssertEqual(series([(0, 60, 5), (6, 60, 11)]).readings.count, 2)
        XCTAssertEqual(series([(0, 100, 5), (1, 100, 6), (2, 100, 7), (3, 100, 8)]).readings.count, 2)
    }

    func testLineShowsResetsBetweenReadings() {
        // The window ended at 5, unseen, and the next one began at 8.
        XCTAssertEqual(corners(LimitPoint.line(through: series([(0, 80, 5), (4, 30, 5), (10, 90, 13)]))),
                       [[0, 80], [4, 30], [5, 30], [5, 100], [8, 100], [10, 90]])
        // The provider reset it early, at 2.
        XCTAssertEqual(corners(LimitPoint.line(through: series([(0, 40, 5), (3, 95, 7)]))), [[0, 40], [2, 40], [2, 100], [3, 95]])
        // More left in the same window, or in an earlier one from another account, is a jump and not a reset.
        XCTAssertEqual(corners(LimitPoint.line(through: series([(0, 40, 5), (3, 70, 5)]))), [[0, 40], [3, 40], [3, 70]])
        XCTAssertEqual(corners(LimitPoint.line(through: series([(0, 40, 5), (1, 70, 3)]))), [[0, 40], [1, 40], [1, 70]])
        XCTAssertEqual(corners(LimitPoint.line(through: series([(0, 40, nil), (1, 70, 3)], minutes: nil))), [[0, 40], [1, 40], [1, 70]])
        XCTAssertTrue(LimitPoint.line(through: LimitSeries(minutes: nil)).isEmpty)
    }

    func testPlotCarriesTheLineToTheEdgesOfItsPeriod() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let day = { (day: Int) in try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: day))) }
        let line = [LimitPoint(time: try day(4), remaining: 100), LimitPoint(time: try day(8), remaining: 60), LimitPoint(time: try day(16), remaining: 20)]
        let now = try day(17)
        func plot(_ period: StatisticsPeriod, _ anchor: Date) -> LimitPlot {
            LimitPlot(line, period: period, anchor: anchor, now: now, calendar: calendar)
        }
        // Sunday, December 6 to Sunday, December 13.
        let week = plot(.week, try day(8))
        XCTAssertEqual(week.points, [LimitPoint(time: try day(6), remaining: 80), line[1], LimitPoint(time: try day(13), remaining: 35)])
        XCTAssertEqual(week.remaining(at: try day(12)), 40)
        XCTAssertEqual(week.remaining(at: try day(8)), 60)
        XCTAssertNil(week.remaining(at: try day(14)))
        let current = plot(.week, now)
        XCTAssertEqual(current.points, [LimitPoint(time: try day(13), remaining: 35), line[2]])
        XCTAssertNil(current.remaining(at: now), "Nothing is known after the last reading.")
        XCTAssertNil(plot(.week, try day(1)).remaining(at: try day(3)), "Nor before the first.")
        XCTAssertEqual(plot(.month, now).points, line)
        XCTAssertTrue(plot(.month, try day(1).addingTimeInterval(-60)).points.isEmpty)
        XCTAssertEqual(plot(.all, now).interval, DateInterval(start: try day(4), end: now))
        XCTAssertGreaterThan(LimitPlot([], period: .all, anchor: now, now: now, calendar: calendar).interval.duration, 0)
    }

    func testLongHistoriesKeepTheirExtremes() {
        let line = (0..<50_000).map { (index: Int) -> LimitPoint in
            let remaining: Double = index == 31_234 ? 1 : Double(100 - index % 50)
            return LimitPoint(time: Self.at(Double(index) / 10), remaining: remaining)
        }
        let plot = LimitPlot(line, period: .all, anchor: Self.start, now: Self.at(5_000))
        XCTAssertLessThanOrEqual(plot.points.count, 241 * 4)
        XCTAssertEqual(plot.points.first, line.first)
        XCTAssertEqual(plot.points.last, line.last)
        XCTAssertEqual(plot.points.map(\.remaining).min(), 1)
        XCTAssertEqual(plot.points.map(\.remaining).max(), 100)
        XCTAssertEqual(plot.points.map(\.time), plot.points.map(\.time).sorted())
    }

    func testReportsRecordOnlyTheWindowsTheyInclude() {
        let store = DesktopStore()
        let reset = Date().addingTimeInterval(40 * Self.hour).timeIntervalSince1970
        func report(_ limits: JSONObject, from harness: Harness) {
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": limits]], from: harness)
        }
        func window(_ used: Int, _ minutes: Int, resets: Double) -> JSONObject {
            ["usedPercent": used, "windowDurationMins": minutes, "resetsAt": resets]
        }
        report(["limitId": "codex", "primary": window(12, 300, resets: reset), "secondary": window(40, 10_080, resets: reset)], from: .codex)
        report(["limitId": "codex", "primary": window(13, 300, resets: reset)], from: .codex)
        // Codex can move its weekly window to the first slot.
        report(["limitId": "codex", "primary": window(41, 10_080, resets: reset)], from: .codex)
        report(["limitId": "claude-code-fable", "limitName": "Fable", "secondary": window(5, 10_080, resets: reset)], from: .claude)
        report(["limitId": "antigravity", "primary": window(5, 300, resets: Date().timeIntervalSince1970 - 10)], from: .antigravity)
        XCTAssertEqual(store.limitHistory.limits.mapValues { $0.readings.map(\.remaining) },
                       ["codex/300": [88, 87], "codex/10080": [60, 59], "claude-code-fable/10080": [95]])
        XCTAssertEqual(store.limitHistory.line("codex/10080").map(\.remaining), [60, 59])
    }

    func testHistoryOutlivesTheAppAndCodexFillsTheGaps() async throws {
        let file = file()
        // Replies to each launch with one reading from before it, and reports what it was asked for.
        let script = """
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            result = {}
            if message["method"] == "statistics/limits":
                since = message["params"]["since"]
                with open(sys.argv[1], "a") as log:
                    log.write(str(since) + "\\n")
                used, time = (70.5, \(Int(Self.at(-9).timeIntervalSince1970))) if since == 0 else (20, \(Int(Self.at(30).timeIntervalSince1970)))
                result = {"windows": [{"windowDurationMins": 10080, "readings": [
                    {"time": time, "usedPercent": used, "resetsAt": \(Int(Self.at(100).timeIntervalSince1970))}]}]}
            print(json.dumps({"id": message["id"], "result": result}), flush=True)
        """
        let log = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("requests")
        func launch() -> DesktopStore {
            DesktopStore(makePeer: { harness in
                RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script, log.path])
            }, limitsFile: file)
        }
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let first = launch()
        // Usage can arrive before the saved history loads.
        first.limitHistory.record(usage(25, resets: Self.at(100)), from: .codex, at: Self.at(0))
        first.limitHistory.record(usage(90, resets: Self.at(100)), from: .claude, at: Self.at(0))
        await first.limitHistory.prepare(store: first)
        XCTAssertEqual(first.limitHistory.limits["codex/10080"]?.readings.map(\.remaining), [30, 25])
        first.limitHistory.record(usage(24, resets: Self.at(100)), from: .codex, at: Self.at(20))
        first.shutdown()

        let second = launch()
        await second.limitHistory.prepare(store: second)
        defer { second.shutdown() }
        XCTAssertEqual(second.limitHistory.limits["codex/10080"]?.readings.map(\.remaining), [30, 25, 24, 80])
        XCTAssertEqual(second.limitHistory.limits["claude-code/10080"]?.readings.map(\.remaining), [90])
        let requests = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { Double($0) }
        XCTAssertEqual(requests.first, 0)
        XCTAssertEqual(try XCTUnwrap(requests.last), Date().timeIntervalSince1970, accuracy: 60, "Only sessions since the last launch are read.")
    }

    func testAnUnreadableHistoryIsSetAside() async throws {
        let file = file(), folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"limits\": 4".utf8).write(to: file)
        let store = DesktopStore(makePeer: { RuntimePeer(harness: $0, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: []) }, limitsFile: file)
        await store.limitHistory.prepare(store: store)
        store.limitHistory.record(usage(50, resets: Self.at(100)), from: .claude, at: Self.at(0))
        store.shutdown()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names.filter { $0.contains("unreadable") }.count, 1, "\(names)")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("claude-code"))
    }
}

extension FilePreviewTests {
    func testClickingALimitOpensItsChart() async throws {
        let store = DesktopStore()
        store.started = true
        let now = Date(), hour: TimeInterval = 3_600
        let reset = now.addingTimeInterval(50 * hour)
        func usage(_ left: Double, _ reset: Date) -> AccountUsage {
            AccountUsage(["primary": ["usedPercent": 100 - Int(left), "windowDurationMins": 300, "resetsAt": now.addingTimeInterval(2 * hour).timeIntervalSince1970] as JSONObject,
                          "secondary": ["usedPercent": 100 - Int(left), "windowDurationMins": 10_080, "resetsAt": reset.timeIntervalSince1970] as JSONObject])
        }
        for step in stride(from: 60 * 24.0, through: 0, by: -3) {
            // Use most of each week, faster on some days than others.
            let time = now.addingTimeInterval(-step * hour), week = 168 * hour
            let end = reset.addingTimeInterval(-(reset.timeIntervalSince(time) / week).rounded(.down) * week)
            let share = 1 - end.timeIntervalSince(time) / week
            store.limitHistory.record(usage(100 - 82 * share - 6 * sin(share * 20), end), from: .claude, at: time)
        }
        store.usage[.claude] = usage(38, reset)
        for scheme in [ColorScheme.dark, .light] {
            let view = SettingsDetail(page: .usage).environment(store).environment(DesktopNavigation())
                .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, nil)
                .environment(\.colorScheme, scheme).hintHost()
            let window = window(view, size: CGSize(width: 720, height: 1100), acceptsKeys: true, backingScale: 2)
            defer { window.orderOut(nil) }
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            try await settle(window, 0.4)
            // The period choices are at the right edge of each chart.
            let choices: CGFloat = 460
            XCTAssertTrue(try visibleText(in: window, matching: "All time", rightOf: choices).isEmpty)
            try click(await renderedCenter("Weekly limit", in: window, snapshot: "limits-closed-\(scheme)"), in: window)
            let week = try await renderedCenter("All time", in: window, snapshot: "limits-week-\(scheme)", rightOf: choices)
            XCTAssertFalse(try visibleText(in: window, matching: "100%").isEmpty)
            /// The dates between the arrows, such as "Dec. 20–26, 2026".
            func dates(_ snapshot: String? = nil) throws -> [String] {
                let year = String(Calendar.current.component(.year, from: now))
                return try visibleText(in: window, snapshot: snapshot, matching: year).map(\.0).filter { !$0.contains("left") }
            }
            let isRange = { (title: String) in title.contains { "-–—".contains($0) } }
            XCTAssertEqual(try dates().map(isRange), [true])
            // Text recognition can join Week and Month, so find Month from the choice beside it.
            try click(CGPoint(x: week.x - 60, y: week.y), in: window)
            try await settle(window, 0.3)
            XCTAssertEqual(try dates("limits-month-\(scheme)").map(isRange), [false])
            // The title of a week that spans two years can push the choices to a second row. A month's title moves them back.
            try click(await renderedCenter("All time", in: window, rightOf: choices), in: window)
            try await settle(window, 0.3)
            XCTAssertEqual(try dates("limits-all-\(scheme)"), [])
            // Each limit opens by itself.
            try click(await renderedCenter("5-hour limit", in: window), in: window)
            try await settle(window, 0.3)
            XCTAssertEqual(try visibleText(in: window, snapshot: "limits-both-\(scheme)", matching: "All time", rightOf: choices).count, 2)
            try click(await renderedCenter("Weekly limit", in: window), in: window)
            try click(await renderedCenter("5-hour limit", in: window), in: window)
            try await settle(window, 0.3)
            XCTAssertTrue(try visibleText(in: window, matching: "All time", rightOf: choices).isEmpty)
        }
    }
}
