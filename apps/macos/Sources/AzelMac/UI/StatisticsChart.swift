import Charts
import SwiftUI

private func statisticsColor(_ harness: Harness) -> Color {
    switch harness {
    case .codex: ProjectPalette.color("blue")
    case .claude: ProjectPalette.color("orange")
    case .antigravity: ProjectPalette.color("teal")
    }
}

func statisticsLogo(_ harness: Harness) -> some View {
    BrandMark.harness(harness, size: 14).foregroundStyle(statisticsColor(harness))
}

struct StatisticsChart: View {
    let summary: TokenSummary
    @Binding var plotCenterOffset: CGFloat

    var body: some View {
        Chart {
            ForEach(summary.buckets) { bucket in
                ForEach(Harness.allCases) { harness in
                    BarMark(x: .value("Date", bucket.day, unit: summary.bucketUnit),
                            y: .value("Tokens", bucket.tokens[harness] ?? 0))
                        .foregroundStyle(by: .value("Harness", harness.title))
                }
            }
        }
        .chartForegroundStyleScale(domain: Harness.allCases.map(\.title), range: Harness.allCases.map(statisticsColor))
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            StatisticsChartHover(proxy: proxy, summary: summary)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    guard let frame = proxy.plotFrame else { return 0 }
                    return geometry[frame].midX - geometry.size.width / 2
                } action: { plotCenterOffset = $0 }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
            AxisGridLine()
            AxisValueLabel(format: Decimal.FormatStyle.number.notation(.compactName))
        } }
        .frame(height: 132)
        .accessibilityLabel(summary.bucketUnit == .month ? "Monthly token usage" : "Daily token usage")
    }
}

private struct StatisticsChartHover: View {
    let proxy: ChartProxy
    let summary: TokenSummary
    @State private var pointer: CGPoint?

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(point) = phase { pointer = point } else { pointer = nil }
            }
            .overlay {
                if let pointer { StatisticsBarTooltip(proxy: proxy, summary: summary, pointer: pointer) }
            }
    }
}

struct StatisticsBarTooltip: View {
    let proxy: ChartProxy
    let summary: TokenSummary
    let pointer: CGPoint

    var body: some View {
        GeometryReader { geometry in
            if let frame = proxy.plotFrame {
                let plot = geometry[frame]
                if plot.contains(pointer), let date: Date = proxy.value(atX: pointer.x - plot.minX),
                   let interval = Calendar.current.dateInterval(of: summary.bucketUnit, for: date),
                   let bucket = summary.buckets.first(where: { $0.day == interval.start }) {
                    // A date-unit bar spans the calendar interval, including short days and unequal months.
                    let middle = interval.start.addingTimeInterval(interval.duration / 2)
                    if let top = proxy.position(for: (x: middle, y: bucket.totalTokens)) {
                        let day = summary.bucketUnit == .month ? bucket.day.formatted(.dateTime.month(.wide).year())
                            : bucket.day.formatted(date: .abbreviated, time: .omitted)
                        BarTooltipAnchor(point: CGPoint(x: plot.minX + top.x, y: plot.minY + top.y),
                                         text: "\(day) · \(bucket.tokenLabel)")
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

extension TokenSummary.Bucket {
    var totalTokens: Int64 { tokens.values.reduce(0, TokenSummary.sum) }

    var tokenLabel: String {
        let total = totalTokens
        var value = Double(total)
        var suffix = ""
        for next in [" thousand tokens", "M", "B"] {
            // Promote a rounded 1,000.0 to 1.0 of the next unit.
            guard (value * 10).rounded() >= 10_000 else { break }
            value /= 1_000
            suffix = next
        }
        guard !suffix.isEmpty else { return total == 1 ? "1 token" : "\(total.formatted()) tokens" }
        let amount = value.formatted(.number.precision(.fractionLength(1)).rounded(rule: .toNearestOrAwayFromZero))
        return amount + suffix
    }
}
