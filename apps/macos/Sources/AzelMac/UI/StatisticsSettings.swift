import Charts
import SwiftUI

struct StatisticsSettings: View {
    @Environment(DesktopStore.self) private var store

    var body: some View {
        StatisticsReport(history: store.statistics) { Task { await store.statistics.refresh(store: store) } }
            .task { await store.statistics.refresh(store: store) }
    }
}

struct StatisticsReport: View {
    let history: StatisticsHistory
    let refresh: () -> Void
    @State private var period: StatisticsPeriod = .all
    @State private var anchor = Date()
    @State private var expanded = false

    var body: some View {
        let now = Date()
        let summary = TokenSummary(history.records, period: period, anchor: anchor, now: now)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                StatisticsPeriodSelector(period: $period)
                Spacer()
                SymbolButton(title: "Refresh statistics", symbol: "arrow.clockwise", side: 25, action: refresh)
                    .disabled(history.loading)
            }.padding(.bottom, 16)
            if let component = period.component {
                HStack(spacing: 5) {
                    SymbolButton(title: "Previous \(period.rawValue.lowercased())", symbol: "chevron.left", side: 23) { move(-1, component) }
                    Text(periodTitle(summary.interval)).fontWeight(.medium)
                    SymbolButton(title: "Next \(period.rawValue.lowercased())", symbol: "chevron.right", side: 23) { move(1, component) }
                        .disabled(summary.interval.end > now)
                }.padding(.bottom, 12)
            }
            if history.loading && !history.hasLoaded {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(loadingTitle) }
                    .foregroundStyle(.secondary).padding(.vertical, 20)
            } else {
                HStack(spacing: 40) {
                    metric(history.unavailable.isEmpty ? "Total tokens" : "Reported tokens", summary.total)
                    if period != .day { metric("Daily average", summary.dailyAverage(summary.total)) }
                }.padding(.vertical, 8)
                if summary.total > 0 && summary.buckets.count > 1 {
                    StatisticsChart(summary: summary).padding(.top, 14)
                }
                harnessBreakdown(summary).padding(.top, 24)
                UsageSection("By model").padding(.top, 24)
                if summary.models.isEmpty {
                    Text("No recorded tokens for this period.").foregroundStyle(.secondary).padding(.vertical, 12)
                }
                ForEach(summary.models.prefix(expanded ? summary.models.count : 6), id: \.key) { model, tokens in
                    HStack(spacing: 8) {
                        BrandMark.harness(model.harness, size: 13).foregroundStyle(.secondary)
                        Text(model.name).lineLimit(2)
                        Spacer()
                        count(tokens)
                    }.padding(.vertical, 9).accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(model.harness.title), \(model.name), \(tokens) tokens")
                    Divider().opacity(0.55)
                }
                if summary.models.count > 6 {
                    Button(expanded ? "Show fewer models" : "Show all \(summary.models.count) models") { expanded.toggle() }
                        .buttonStyle(.plain).foregroundStyle(PanelColor.accent).padding(.top, 10)
                }
            }
            ForEach(history.issues, id: \.self) { Text($0).font(DesktopFont.caption).foregroundStyle(.secondary).padding(.top, 8) }
        }
    }

    @ViewBuilder private func harnessBreakdown(_ summary: TokenSummary) -> some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 0) {
            GridRow {
                Text("By harness").font(DesktopFont.font(size: 15, weight: .medium))
                    .foregroundStyle(PanelColor.ink).accessibilityAddTraits(.isHeader).frame(maxWidth: .infinity, alignment: .leading)
                if period != .day { Text("Per day") }
                Text("Share")
                Text("Tokens")
            }.padding(.bottom, 11)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Harness.allCases) { harness in
                let tokens = summary.harnesses[harness] ?? 0
                GridRow {
                    HStack(spacing: 8) {
                        Circle().fill(statisticsColor(harness)).frame(width: 7, height: 7)
                        Text(harness.title).font(DesktopFont.font(size: 13)).foregroundStyle(PanelColor.ink)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if history.unavailable.contains(harness) {
                        Text("Unavailable").gridCellColumns(period == .day ? 2 : 3)
                    } else {
                        if period != .day { count(summary.dailyAverage(tokens)).gridColumnAlignment(.trailing) }
                        Text(summary.total == 0 ? "—" : (Double(tokens) / Double(summary.total)).formatted(.percent.precision(.fractionLength(0...1))))
                            .monospacedDigit().gridColumnAlignment(.trailing)
                        count(tokens).font(DesktopFont.font(size: 13)).foregroundStyle(PanelColor.ink).gridColumnAlignment(.trailing)
                    }
                }.padding(.vertical, 9).accessibilityElement(children: .combine)
                Divider().opacity(0.55).gridCellUnsizedAxes(.horizontal)
            }
        }.font(DesktopFont.caption).foregroundStyle(.secondary)
    }

    private var loadingTitle: String {
        if history.pending.count == 1, let harness = history.pending.first { return "Reading \(harness.title) history…" }
        return "Reading token history…"
    }

    private static let weekFormatter: DateIntervalFormatter = {
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private func move(_ step: Int, _ component: Calendar.Component) {
        let start = Calendar.current.dateInterval(of: component, for: anchor)!.start
        anchor = Calendar.current.date(byAdding: component, value: step, to: start) ?? anchor
    }

    private func periodTitle(_ interval: DateInterval) -> String {
        switch period {
        case .month: interval.start.formatted(.dateTime.month(.wide).year())
        case .week: Self.weekFormatter.string(from: interval.start, to: interval.end.addingTimeInterval(-1))
        case .day, .all: interval.start.formatted(date: .abbreviated, time: .omitted)
        }
    }

    private func count(_ value: Int64) -> some View {
        Text(value.formatted(.number.notation(.compactName))).monospacedDigit().azelHelp("\(value.formatted()) tokens")
    }

    private func metric(_ title: String, _ value: Int64) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(DesktopFont.caption).foregroundStyle(.secondary)
            count(value).font(DesktopFont.font(size: 23, weight: .semibold))
        }.accessibilityElement(children: .combine)
    }
}

private struct StatisticsPeriodSelector: View {
    @Binding var period: StatisticsPeriod
    @FocusState private var focus: StatisticsPeriod?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(StatisticsPeriod.allCases, id: \.self) { choice in
                Button {
                    period = choice
                    focus = choice
                } label: {
                    Text(choice.rawValue).font(DesktopFont.font(size: 12, weight: period == choice ? .semibold : .regular))
                        .padding(.horizontal, 10).frame(height: 24)
                }
                .buttonStyle(HoverButtonStyle(active: period == choice, radius: 12))
                .foregroundStyle(period == choice ? PanelColor.ink : PanelColor.secondaryInk)
                .focusable().focused($focus, equals: choice)
                .accessibilityAddTraits(period == choice ? .isSelected : [])
            }
        }
        .padding(3).background(PanelColor.strip, in: Capsule())
        .overlay { Capsule().strokeBorder(PanelColor.line).allowsHitTesting(false) }
        .accessibilityElement(children: .contain).accessibilityLabel("Period")
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { event in
            let choices = StatisticsPeriod.allCases
            guard let focus, let index = choices.firstIndex(of: focus) else { return .ignored }
            let next = index + (event.key == .rightArrow ? 1 : -1)
            period = choices[min(choices.count - 1, max(0, next))]
            self.focus = period
            return .handled
        }
    }
}

private func statisticsColor(_ harness: Harness) -> Color {
    switch harness {
    case .codex: ProjectPalette.color("blue")
    case .claude: ProjectPalette.color("orange")
    case .antigravity: ProjectPalette.color("teal")
    }
}

private struct StatisticsChart: View {
    let summary: TokenSummary
    @State private var hoveredDay: Date?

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
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    guard case let .active(point) = phase, let plot = proxy.plotFrame,
                          geometry[plot].contains(point),
                          let date: Date = proxy.value(atX: point.x - geometry[plot].minX)
                    else { hoveredDay = nil; return }
                    hoveredDay = Calendar.current.dateInterval(of: summary.bucketUnit, for: date)?.start
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if let bucket = summary.buckets.first(where: { $0.day == hoveredDay }) {
                let day = summary.bucketUnit == .month ? bucket.day.formatted(.dateTime.month(.wide).year())
                    : bucket.day.formatted(date: .abbreviated, time: .omitted)
                Text("\(day) · \(bucket.tokens.values.reduce(0, +).formatted()) tokens")
                    .font(DesktopFont.caption).padding(6).background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 5))
                    .allowsHitTesting(false)
            }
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
