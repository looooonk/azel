import SwiftUI

struct StatisticsSettings: View {
    @Environment(DesktopStore.self) private var store
    @Environment(\.scenePhase) private var phase
    var refreshInterval: Duration = .seconds(60)

    var body: some View {
        StatisticsReport(history: store.statistics)
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    await store.statistics.refresh(store: store)
                    try? await Task.sleep(for: refreshInterval)
                }
            }
    }
}

struct StatisticsReport: View {
    let history: StatisticsHistory
    @State private var period: StatisticsPeriod = .all
    @State private var anchor: Date?
    @State private var expanded = false
    @State private var plotCenterOffset: CGFloat = 0

    var body: some View {
        let now = Date()
        let summary = history.summary(period: period, anchor: anchor, now: now)
        let initialLoad = history.loading && !history.hasLoaded
        VStack(alignment: .leading, spacing: 0) {
            if initialLoad {
                HStack(spacing: 8) { LoadingOrbit(); Text(loadingTitle) }
                    .foregroundStyle(.secondary).padding(.vertical, 20)
            } else {
                HStack(spacing: 40) {
                    metric(history.unavailable.isEmpty ? "Total tokens" : "Reported tokens", summary.total)
                    metric("Daily average", summary.dailyAverage(summary.total))
                    if history.loading {
                        Text("Updating…").font(DesktopFont.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 8)
                if summary.total > 0 {
                    StatisticsChart(summary: summary, plotCenterOffset: $plotCenterOffset).padding(.top, 14)
                }
            }
            StatisticsPeriodControls(period: $period, anchor: $anchor, interval: summary.interval, now: now,
                                     centerOffset: !initialLoad && summary.total > 0 ? plotCenterOffset : 0)
                .padding(.top, 12)
            if !initialLoad {
                harnessBreakdown(summary).padding(.top, 24)
                UsageSection("By model").padding(.top, 24)
                if summary.models.isEmpty {
                    Text("No recorded tokens for this period.").foregroundStyle(.secondary).padding(.vertical, 12)
                }
                ForEach(summary.models.prefix(expanded ? summary.models.count : 6), id: \.key) { model, tokens in
                    HStack(spacing: 8) {
                        statisticsLogo(model.harness)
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
                Text("Per day")
                Text("Share")
                Text("Tokens")
            }.padding(.bottom, 11)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Harness.allCases) { harness in
                let tokens = summary.harnesses[harness] ?? 0
                GridRow {
                    HStack(spacing: 8) {
                        statisticsLogo(harness)
                        Text(harness.title).font(DesktopFont.font(size: 13)).foregroundStyle(PanelColor.ink)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if history.unavailable.contains(harness) {
                        Text("Unavailable").gridCellColumns(3)
                    } else {
                        count(summary.dailyAverage(tokens)).gridColumnAlignment(.trailing)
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

extension StatisticsPeriod {
    func title(for interval: DateInterval, locale: Locale = .autoupdatingCurrent) -> String {
        let title: String
        switch self {
        case .month:
            title = interval.start.formatted(.dateTime.month(.abbreviated).year().locale(locale))
        case .week:
            let lastDay = interval.end.addingTimeInterval(-1)
            title = (interval.start..<lastDay).formatted(.interval.month(.abbreviated).day().year().locale(locale))
        case .all:
            return rawValue
        }
        // Keep Foundation's localized date order and range elision. English month labels use three letters and a dot.
        guard locale.language.languageCode == .english else { return title }
        return title.replacingOccurrences(of: #"\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?"#,
                                          with: "$1.", options: .regularExpression)
    }
}

/// Moves between weeks or months, and chooses how much time a chart covers.
struct StatisticsPeriodControls: View {
    @Binding var period: StatisticsPeriod
    /// A date in the period shown, or nil to follow the current one.
    @Binding var anchor: Date?
    let interval: DateInterval
    let now: Date
    /// The distance from the middle of the controls to the middle of the plot above them.
    let centerOffset: CGFloat

    var body: some View {
        StatisticsPeriodLayout(centerOffset: centerOffset) {
            if let component = period.component {
                HStack(spacing: 5) {
                    SymbolButton(title: "Previous \(period.rawValue.lowercased())", symbol: "chevron.left", side: 23) {
                        move(-1, by: component)
                    }
                    Text(period.title(for: interval)).fontWeight(.medium)
                    SymbolButton(title: "Next \(period.rawValue.lowercased())", symbol: "chevron.right", side: 23) {
                        move(1, by: component)
                    }.disabled(interval.end > now)
                }
            }
            StatisticsPeriodSelector(period: $period)
        }
    }

    private func move(_ step: Int, by component: Calendar.Component) {
        let calendar = Calendar.current
        guard let date = calendar.date(byAdding: component, value: step, to: interval.start) else { return }
        // Following the current period also lets an open page roll over at midnight.
        anchor = calendar.isDate(date, equalTo: Date(), toGranularity: component) ? nil : date
    }
}

/// Keep the navigator on the plot's centerline. Drop the trailing picker to a second row when it would overlap.
private struct StatisticsPeriodLayout: Layout {
    let centerOffset: CGFloat

    private func frames(width: CGFloat, subviews: Subviews) -> (navigator: CGRect, picker: CGRect) {
        let pickerSize = subviews.last!.sizeThatFits(.unspecified)
        var picker = CGRect(origin: CGPoint(x: width - pickerSize.width, y: 0), size: pickerSize)
        guard subviews.count == 2 else { return (.zero, picker) }

        let size = subviews[0].sizeThatFits(.unspecified)
        let x = min(max(0, (width - size.width) / 2 + centerOffset), max(0, width - size.width))
        var navigator = CGRect(origin: CGPoint(x: x, y: 0), size: size)
        if navigator.maxX + 12 > picker.minX {
            picker.origin.y = navigator.maxY + 6
        } else {
            let height = max(size.height, picker.height)
            navigator.origin.y = (height - size.height) / 2
            picker.origin.y = (height - picker.height) / 2
        }
        return (navigator, picker)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let (navigator, picker) = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: max(navigator.maxY, picker.maxY))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (navigator, picker) = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews.reversed(), [picker, navigator]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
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
                .focusable().focusEffectDisabled().focused($focus, equals: choice)
                .overlay {
                    if period == choice || focus == choice {
                        Capsule().strokeBorder(period == choice ? PanelColor.accent : PanelColor.secondaryInk, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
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
