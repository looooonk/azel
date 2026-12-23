import Charts
import SwiftUI

/// The percentage of one limit left over time, with the same periods as the Statistics page.
struct LimitHistoryView: View {
    @Environment(DesktopStore.self) private var store
    let id: String
    let harness: Harness
    let now: Date
    @State private var period: StatisticsPeriod = .week
    @State private var anchor: Date?
    @State private var plotCenterOffset: CGFloat = 0

    var body: some View {
        let line = store.limitHistory.line(id)
        let plot = LimitPlot(line, period: period, anchor: anchor ?? now, now: now)
        VStack(alignment: .leading, spacing: 0) {
            if plot.points.isEmpty {
                Text(line.first.map { "Nothing recorded for this period. Records begin \($0.time.formatted(date: .abbreviated, time: .omitted))." }
                    ?? "Nothing recorded yet.")
                    .font(DesktopFont.font(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 132)
            } else {
                LimitChart(plot: plot, latest: line.last, harness: harness, plotCenterOffset: $plotCenterOffset)
            }
            StatisticsPeriodControls(period: $period, anchor: $anchor, interval: plot.interval, now: now,
                                     centerOffset: plot.points.isEmpty ? 0 : plotCenterOffset)
                .padding(.top, 12)
        }
    }
}

private struct LimitChart: View {
    let plot: LimitPlot
    /// The newest reading, which gets a dot while its period is shown.
    let latest: LimitPoint?
    let harness: Harness
    @Binding var plotCenterOffset: CGFloat

    var body: some View {
        let color = statisticsColor(harness)
        Chart {
            ForEach(Array(plot.points.enumerated()), id: \.offset) { _, point in
                AreaMark(x: .value("Time", point.time), yStart: .value("Empty", 0), yEnd: .value("Left", point.remaining))
                    .foregroundStyle(LinearGradient(colors: [color.opacity(0.34), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.time), y: .value("Left", point.remaining))
                    .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            if let latest, latest == plot.points.last {
                PointMark(x: .value("Time", latest.time), y: .value("Left", latest.remaining))
                    .foregroundStyle(color).symbolSize(36)
            }
        }
        .chartLegend(.hidden)
        .chartXScale(domain: plot.interval.start...plot.interval.end)
        .chartYScale(domain: 0...100)
        .chartOverlay { proxy in
            LimitChartHover(proxy: proxy, plot: plot, color: color)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    guard let frame = proxy.plotFrame else { return 0 }
                    return geometry[frame].midX - geometry.size.width / 2
                } action: { plotCenterOffset = $0 }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
        .chartYAxis { AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
            AxisGridLine()
            AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
        } }
        .frame(height: 132)
        .accessibilityLabel("Percentage left over time")
    }
}

/// Follows the pointer along the line. Its position stays here, so moving it doesn't draw the chart again.
private struct LimitChartHover: View {
    let proxy: ChartProxy
    let plot: LimitPlot
    let color: Color
    @State private var pointer: CGPoint?

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(point) = phase { pointer = point } else { pointer = nil }
            }
            .overlay { if let pointer { LimitTooltip(proxy: proxy, plot: plot, color: color, pointer: pointer) } }
    }
}

struct LimitTooltip: View {
    let proxy: ChartProxy
    let plot: LimitPlot
    let color: Color
    let pointer: CGPoint

    var body: some View {
        GeometryReader { geometry in
            if let frame = proxy.plotFrame {
                let area = geometry[frame]
                if area.contains(pointer), let time: Date = proxy.value(atX: pointer.x - area.minX),
                   let remaining = plot.remaining(at: time), let y = proxy.position(forY: remaining) {
                    let point = CGPoint(x: pointer.x, y: area.minY + y)
                    Rectangle().fill(PanelColor.line).frame(width: 1, height: area.height)
                        .position(x: point.x, y: area.midY)
                    Circle().fill(color).stroke(PanelColor.sidebar, lineWidth: 2).frame(width: 9, height: 9).position(point)
                    BarTooltipAnchor(point: CGPoint(x: point.x, y: point.y - 4),
                                     text: "\(time.formatted(date: .abbreviated, time: .shortened)) · \(Int(remaining.rounded()))% left")
                }
            }
        }
        .allowsHitTesting(false)
    }
}
