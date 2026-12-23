import Foundation

/// What a limit showed at one moment.
struct LimitReading: Codable, Equatable {
    var time: Date
    /// The percentage left.
    let remaining: Int
    var reset: Date?

    // A long history repeats these names thousands of times.
    private enum CodingKeys: String, CodingKey { case time = "t", remaining = "left", reset = "ends" }

    /// Whether both readings come from the same window. Harnesses round its reset time to slightly different seconds.
    func sharesWindow(with other: Self) -> Bool {
        guard let reset, let end = other.reset else { return true }
        return abs(reset.timeIntervalSince(end)) <= 300
    }

    /// Whether nothing changed between the readings. The reset time of an untouched window moves along with the clock.
    fileprivate func repeats(_ other: Self) -> Bool {
        remaining == other.remaining && (remaining == 100 || sharesWindow(with: other))
    }
}

/// One limit's readings, oldest first. Only the first and last at each percentage are kept.
struct LimitSeries: Codable, Equatable {
    /// The length of the limit's window, if the harness reports one.
    let minutes: Int?
    private(set) var readings: [LimitReading] = []

    init(minutes: Int?) { self.minutes = minutes }

    mutating func append(_ reading: LimitReading) {
        let count = readings.count
        if let last = readings.last {
            guard reading.time >= last.time else { return }
            if count > 1, reading.repeats(last), last.repeats(readings[count - 2]) {
                readings[count - 1] = reading
                return
            }
        }
        readings.append(reading)
    }

    /// Adds readings from any time.
    mutating func merge(_ others: [LimitReading]) {
        let all = (readings + others).sorted { $0.time < $1.time }
        readings = []
        for reading in all { append(reading) }
    }
}

/// How much of each usage limit was left over time. Harnesses only report the present, so Azel records it.
@Observable @MainActor
final class LimitHistory {
    private struct Archive: Codable {
        var codexImported: Date?
        var limits: [String: LimitSeries] = [:]
    }

    private(set) var limits: [String: LimitSeries] = [:]
    @ObservationIgnored private var lines: [String: [LimitPoint]] = [:]
    /// When Codex's own records were last read. Later ones can hold usage from while Azel was closed.
    @ObservationIgnored private var codexImported: Date?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var saving: Task<Void, Never>?
    private let file: URL?
    private let writer = DispatchQueue(label: "azel.limit.history", qos: .utility)

    init(file: URL? = nil) { self.file = file }

    /// Identifies a limit across readings. A harness can move a window between its two slots, so its length decides.
    static func id(_ limit: String, _ window: AccountUsage.Window, slot: String) -> String {
        "\(limit)/\(window.minutes.map(String.init) ?? slot)"
    }

    /// Records the limits in a harness's report. Leave out any carried over from an earlier one.
    func record(_ usage: AccountUsage, from harness: Harness, at now: Date = .now) {
        func add(_ limit: String, _ primary: AccountUsage.Window?, _ secondary: AccountUsage.Window?) {
            for (window, slot) in [(primary, "primary"), (secondary, "secondary")] {
                // A window that has ended says nothing about the present.
                guard let window, window.reset.map({ $0 > now }) ?? true else { continue }
                let id = Self.id(limit, window, slot: slot)
                var series = limits[id] ?? LimitSeries(minutes: window.minutes)
                series.append(LimitReading(time: now, remaining: window.remaining, reset: window.reset))
                update(id, series)
            }
        }
        add(harness.limitID, usage.primary, usage.secondary)
        for limit in usage.models { add(limit.id, limit.primary, limit.secondary) }
        save(after: .seconds(60))
    }

    private func update(_ id: String, _ series: LimitSeries) {
        guard limits[id] != series else { return }
        limits[id] = series
        lines[id] = nil
    }

    /// The line a limit's chart draws, kept until its readings change.
    func line(_ id: String) -> [LimitPoint] {
        guard let series = limits[id] else { return [] } // Also subscribes to changes on a cache hit.
        if let line = lines[id] { return line }
        let line = LimitPoint.line(through: series)
        lines[id] = line
        return line
    }

    /// Loads the saved readings, then adds what Codex recorded since the last launch.
    func prepare(store: DesktopStore) async {
        guard let file, !loaded else { return }
        await load(file)
        // Without a reply, the next launch asks for the same period again.
        try? await importCodex(store)
    }

    private func load(_ file: URL) async {
        let saved = await Task.detached(priority: .userInitiated) { () -> Archive? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            if let archive = try? JSONDecoder().decode(Archive.self, from: data) { return archive }
            // These readings can't be collected again, so never write over a file that can't be read.
            let aside = file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: file, to: aside)
            return nil
        }.value
        loaded = true
        guard let saved else { return }
        codexImported = saved.codexImported
        for (id, var series) in saved.limits {
            // Usage can arrive before the file does.
            series.merge(limits[id]?.readings ?? [])
            update(id, series)
        }
    }

    private func importCodex(_ store: DesktopStore) async throws {
        let started = Date()
        let peer = try await store.connect(.claude) // The desktop helper that also reads statistics.
        let reply = try await peer.request("statistics/limits", ["since": Int(codexImported?.timeIntervalSince1970 ?? 0)])
        guard let windows = reply["windows"] as? [JSONObject] else { throw DesktopError("Missing limit history.") }
        for window in windows {
            guard let minutes = window["windowDurationMins"] as? Int, let rows = window["readings"] as? [JSONObject] else { continue }
            let id = "\(Harness.codex.limitID)/\(minutes)"
            var series = limits[id] ?? LimitSeries(minutes: minutes)
            series.merge(rows.compactMap { row in
                guard let time = row["time"] as? NSNumber, let limit = AccountUsage.Window(row) else { return nil }
                return LimitReading(time: Date(timeIntervalSince1970: time.doubleValue), remaining: limit.remaining, reset: limit.reset)
            })
            update(id, series)
        }
        codexImported = started
        save(after: .zero)
    }

    private func save(after delay: Duration) {
        guard file != nil, loaded, saving == nil else { return }
        saving = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.write()
        }
    }

    private func write() {
        saving = nil
        guard let file else { return }
        let archive = Archive(codexImported: codexImported, limits: limits)
        writer.async {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(archive).write(to: file, options: .atomic)
            } catch {
                // The next change tries again, and the charts keep working from memory.
            }
        }
    }

    /// Writes any unsaved readings before the app quits.
    func flush() {
        if let saving {
            saving.cancel()
            write()
        }
        writer.sync {}
    }
}

@MainActor
extension DesktopStore {
    /// Loads the limit history and keeps it going while Azel is open. The limits also cover usage outside Azel, which
    /// only a new read shows.
    func trackLimits() {
        Task { [weak self] in
            if let self { await limitHistory.prepare(store: self) }
            while true {
                do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
                guard let self, !shuttingDown else { return }
                for harness in Harness.allCases { refreshUsageIfNeeded(harness) }
            }
        }
    }
}
