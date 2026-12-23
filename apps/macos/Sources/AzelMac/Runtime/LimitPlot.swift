import Foundation

/// A corner of the line that follows a limit's remaining percentage.
struct LimitPoint: Equatable {
    let time: Date
    let remaining: Double

    /// Connects a limit's readings. The line rises straight up to 100% where a window ended, even if that happened
    /// between two readings, and stays there until the next window began.
    static func line(through series: LimitSeries) -> [LimitPoint] {
        var line: [LimitPoint] = []
        line.reserveCapacity(series.readings.count)
        func add(_ time: Date, _ remaining: Double) {
            let point = LimitPoint(time: time, remaining: remaining)
            if line.last != point { line.append(point) }
        }
        var previous: LimitReading?
        for reading in series.readings {
            defer {
                add(reading.time, Double(reading.remaining))
                previous = reading
            }
            guard let last = previous else { continue }
            if !last.sharesWindow(with: reading), let end = last.reset, let nextEnd = reading.reset, nextEnd > end {
                let start = series.minutes.map { nextEnd.addingTimeInterval(-Double($0) * 60) } ?? reading.time
                // A provider can also reset a limit early, which starts the next window before the last one's end.
                let reset = min(max(min(end, start), last.time), reading.time)
                add(reset, Double(last.remaining))
                add(reset, 100)
                if start > reset, start < reading.time { add(start, 100) }
            } else if reading.remaining > last.remaining {
                add(reading.time, Double(last.remaining))
            }
        }
        return line
    }
}

/// The part of a limit's line in one week, one month, or all of its history.
struct LimitPlot {
    let interval: DateInterval
    private(set) var points: [LimitPoint] = []

    /// - Parameters:
    ///   - line: The whole line, oldest point first.
    ///   - anchor: A date in the week or month to show.
    ///   - detail: The number of slices of time whose extremes are kept when the line has more points than fit.
    init(_ line: [LimitPoint], period: StatisticsPeriod, anchor: Date, now: Date, detail: Int = 240, calendar: Calendar = .current) {
        interval = period.component.flatMap { calendar.dateInterval(of: $0, for: anchor) } ?? {
            let start = calendar.startOfDay(for: min(line.first?.time ?? now, now))
            return DateInterval(start: start, end: max(now, start.addingTimeInterval(3_600)))
        }()
        guard let first = line.firstIndex(where: { $0.time >= interval.start }) else { return }
        let end = line[first...].firstIndex { $0.time > interval.end } ?? line.endIndex
        var visible = Array(line[first..<end])
        // Carry the line to the edges it crosses.
        if first > 0, visible.first?.time != interval.start {
            visible.insert(Self.point(at: interval.start, from: line[first - 1], to: line[first]), at: 0)
        }
        if end < line.endIndex, end > 0, visible.last?.time != interval.end {
            visible.append(Self.point(at: interval.end, from: line[end - 1], to: line[end]))
        }
        points = visible.count > detail * 4 ? Self.thin(visible, in: interval, slices: detail) : visible
    }

    private static func point(at time: Date, from start: LimitPoint, to end: LimitPoint) -> LimitPoint {
        let span = end.time.timeIntervalSince(start.time)
        let share = span > 0 ? time.timeIntervalSince(start.time) / span : 1
        return LimitPoint(time: time, remaining: start.remaining + (end.remaining - start.remaining) * share)
    }

    /// Keeps where the line enters and leaves each slice, and the highest and lowest points between.
    private static func thin(_ points: [LimitPoint], in interval: DateInterval, slices: Int) -> [LimitPoint] {
        func slice(_ point: LimitPoint) -> Int {
            Int(point.time.timeIntervalSince(interval.start) / interval.duration * Double(slices))
        }
        var result: [LimitPoint] = []
        var start = points.startIndex
        while start < points.endIndex {
            let current = slice(points[start])
            let end = points[start...].firstIndex { slice($0) != current } ?? points.endIndex
            let range = start..<end
            let low = range.min { points[$0].remaining < points[$1].remaining } ?? start
            let high = range.max { points[$0].remaining < points[$1].remaining } ?? start
            for index in Set([start, low, high, end - 1]).sorted() { result.append(points[index]) }
            start = end
        }
        return result
    }

    /// The percentage left at a time, or nil outside the line.
    func remaining(at time: Date) -> Double? {
        guard let next = points.firstIndex(where: { $0.time >= time }) else { return nil }
        if points[next].time == time { return points[next].remaining }
        return next > 0 ? Self.point(at: time, from: points[next - 1], to: points[next]).remaining : nil
    }
}
