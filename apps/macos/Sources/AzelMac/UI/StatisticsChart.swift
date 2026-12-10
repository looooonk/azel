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
        .chartOverlay { proxy in StatisticsChartHover(proxy: proxy, summary: summary) }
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
            if let plot = proxy.plotFrame, geometry[plot].contains(pointer),
               let date: Date = proxy.value(atX: pointer.x - geometry[plot].minX),
               let start = Calendar.current.dateInterval(of: summary.bucketUnit, for: date)?.start,
               let bucket = summary.buckets.first(where: { $0.day == start }) {
                let day = summary.bucketUnit == .month ? start.formatted(.dateTime.month(.wide).year())
                    : start.formatted(date: .abbreviated, time: .omitted)
                CursorTooltip(point: pointer, text: "\(day) · \(bucket.tokenLabel)")
            }
        }
        .allowsHitTesting(false)
    }
}

extension TokenSummary.Bucket {
    var tokenLabel: String {
        let total = tokens.values.reduce(0, +)
        var value = Double(total)
        var unit = ""
        for next in ["thousand", "million", "billion"] {
            // Promote a rounded 1,000.0 to 1.0 of the next unit.
            guard (value * 10).rounded() >= 10_000 else { break }
            value /= 1_000
            unit = next
        }
        guard !unit.isEmpty else { return total == 1 ? "1 token" : "\(total.formatted()) tokens" }
        let amount = value.formatted(.number.precision(.fractionLength(1)).rounded(rule: .toNearestOrAwayFromZero))
        return "\(amount) \(unit) tokens"
    }
}
