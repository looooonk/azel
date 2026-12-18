import Foundation

struct DailyTokens: Codable, Equatable {
    let day: Date
    let harness: Harness
    let model: String
    let tokens: Int64

    /// The helper groups events by the local calendar date when they occurred.
    static func decode(_ reply: JSONObject, harness: Harness) throws -> [Self] {
        guard let rows = reply["rows"] as? [JSONObject] else { throw DesktopError("Missing token history.") }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd"
        date.timeZone = .current
        var dates: [String: Date] = [:]
        return try rows.map { row in
            guard let label = row["day"] as? String, let day = dates[label] ?? date.date(from: label),
                  let model = row["model"] as? String, let tokens = row["tokens"] as? Int64, tokens >= 0
            else { throw DesktopError("Could not read a token count.") }
            dates[label] = day
            return Self(day: day, harness: harness, model: model, tokens: tokens)
        }
    }
}

enum StatisticsPeriod: String, CaseIterable {
    case week = "Week", month = "Month", all = "All time"

    var component: Calendar.Component? {
        switch self {
        case .week: .weekOfYear
        case .month: .month
        case .all: nil
        }
    }
}

struct TokenSummary {
    struct Model: Hashable { let harness: Harness; let name: String }
    struct Bucket: Identifiable {
        var id: Date { day }
        let day: Date
        var tokens: [Harness: Int64]
    }

    let interval: DateInterval
    let bucketUnit: Calendar.Component
    let buckets: [Bucket]
    let harnesses: [Harness: Int64]
    let models: [(key: Model, value: Int64)]
    let total: Int64
    let days: Int

    func dailyAverage(_ tokens: Int64) -> Int64 {
        let count = Int64(days)
        let (whole, remainder) = tokens.quotientAndRemainder(dividingBy: count)
        return whole + (remainder >= (count + 1) / 2 ? 1 : 0)
    }

    /// Imported counts are nonnegative. Keep an out-of-range sum from
    /// wrapping or crashing the chart when several histories are combined.
    static func sum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (total, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : total
    }

    init(_ records: [DailyTokens], period: StatisticsPeriod, anchor: Date, now: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let interval = period.component.flatMap { calendar.dateInterval(of: $0, for: anchor) }
            ?? DateInterval(start: min(records.lazy.map(\.day).min() ?? today, today), end: tomorrow)
        self.interval = interval
        let end = min(tomorrow, interval.end)
        days = max(1, calendar.dateComponents([.day], from: interval.start, to: end).day ?? 1)
        let unit: Calendar.Component = period == .all && days > 60 ? .month : .day
        bucketUnit = unit
        var byModel: [Model: Int64] = [:], byHarness: [Harness: Int64] = [:]
        var timeline: [Date: [Harness: Int64]] = [:]
        var modelNames: [String: String] = [:]
        var bucketForDay: [Date: Date] = [:]
        for record in records where record.day >= interval.start && record.day < end {
            let name = modelNames[record.model] ?? ModelChoice.historyName(record.model)
            modelNames[record.model] = name
            let model = Model(harness: record.harness, name: name)
            byModel[model] = Self.sum(byModel[model] ?? 0, record.tokens)
            byHarness[record.harness] = Self.sum(byHarness[record.harness] ?? 0, record.tokens)
            let bucket = bucketForDay[record.day] ?? calendar.dateInterval(of: unit, for: record.day)!.start
            bucketForDay[record.day] = bucket
            let current = timeline[bucket]?[record.harness] ?? 0
            timeline[bucket, default: [:]][record.harness] = Self.sum(current, record.tokens)
        }
        harnesses = byHarness
        models = byModel.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return ($0.key.name, $0.key.harness.rawValue) < ($1.key.name, $1.key.harness.rawValue)
        }
        total = byHarness.values.reduce(0, Self.sum)
        var bins: [Bucket] = []
        var day = calendar.dateInterval(of: unit, for: interval.start)!.start
        while day < (period == .all ? end : interval.end) {
            bins.append(Bucket(day: day, tokens: timeline[day] ?? [:]))
            day = calendar.date(byAdding: unit, value: 1, to: day)!
        }
        buckets = bins
    }
}

/// Keep an in-flight read when switching tabs. Each harness scans independently on the desktop helper.
@Observable @MainActor
final class StatisticsHistory {
    var records: [DailyTokens] = [] {
        didSet { cached = nil }
    }

    private struct Selection: Equatable {
        let period: StatisticsPeriod
        let anchor: Date
        let today: Date
        let calendar: Calendar
    }

    @ObservationIgnored private var cached: (Selection, TokenSummary)?

    /// Chart measurements and expanding the model list can re-evaluate
    /// the report several times with the same period and daily counts.
    func summary(period: StatisticsPeriod, anchor: Date?, now: Date, calendar: Calendar = .current) -> TokenSummary {
        let rows = records // Remain subscribed to changes even on a cache hit.
        let today = calendar.startOfDay(for: now)
        let selection = Selection(period: period, anchor: anchor ?? today, today: today, calendar: calendar)
        if let (last, summary) = cached, last == selection { return summary }
        let summary = TokenSummary(rows, period: period, anchor: selection.anchor, now: now, calendar: calendar)
        cached = (selection, summary)
        return summary
    }

    var loading = false
    var issues: [String] = []
    private(set) var hasLoaded = false
    private(set) var pending: Set<Harness> = []
    private(set) var unavailable: Set<Harness> = []

    private let file: URL?
    private var snapshot = StatisticsCache()

    init(file: URL? = nil) {
        self.file = file
    }

    /// Warm a first install in the background. On later launches, defer the history scan
    /// until the user actually views Statistics.
    func prepare(store: DesktopStore) async {
        guard let file, !loading, !hasLoaded else { return }
        let saved = await StatisticsCache.read(from: file)
        guard !loading, !hasLoaded else { return }
        if let saved { show(saved) }
        else { await scan(store: store) }
    }

    private func show(_ next: StatisticsCache, errors: [Harness: String] = [:]) {
        if snapshot != next {
            snapshot = next
            records = Harness.allCases.flatMap { next.reports[$0]?.rows ?? [] }
        }
        unavailable = Set(Harness.allCases).subtracting(next.reports.keys)
        issues = Harness.allCases.compactMap { harness in
            let report = next.reports[harness]
            if let error = errors[harness] {
                let fallback = report == nil ? "" : " Showing saved totals."
                return "\(harness.title) · \(error)\(fallback)"
            }
            guard let count = report?.skipped, count > 0 else { return nil }
            return "\(harness.title) · \(count) unreadable history files"
        }
        hasLoaded = true
    }

    func refresh(store: DesktopStore) async {
        guard !loading else { return }
        if !hasLoaded, let file {
            let saved = await StatisticsCache.read(from: file)
            guard !loading else { return }
            if !hasLoaded, let saved { show(saved) }
        }
        await scan(store: store)
    }

    private func scan(store: DesktopStore) async {
        loading = true
        defer { loading = false }
        pending = Set(Harness.allCases)
        var next = snapshot.matchesEnvironment ? snapshot : StatisticsCache()
        var errors: [Harness: String] = [:]
        await withTaskGroup(of: (Harness, Result<StatisticsCache.Report, Error>).self) { group in
            for harness in Harness.allCases {
                group.addTask { @MainActor in
                    do {
                        let peer = try await store.connect(.claude) // Shared desktop RPC, also used for the project catalog.
                        let reply = try await peer.request("statistics/read", ["harness": harness.rawValue])
                        let skipped = reply["skippedFiles"] as? Int ?? 0
                        let rows = try await Task.detached(priority: .userInitiated) {
                            try DailyTokens.decode(reply, harness: harness)
                        }.value
                        return (harness, .success(.init(rows: rows, skipped: skipped)))
                    } catch {
                        return (harness, .failure(error))
                    }
                }
            }
            for await (harness, result) in group {
                pending.remove(harness)
                switch result {
                case .success(let report): next.reports[harness] = report
                case .failure(let error): errors[harness] = error.localizedDescription
                }
            }
        }
        let changed = next != snapshot
        show(next, errors: errors)
        if changed, let file { await next.save(to: file) }
    }
}
