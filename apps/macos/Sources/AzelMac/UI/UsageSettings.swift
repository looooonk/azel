import SwiftUI

/// The Usage settings page: plan, limit windows and credits each harness reports for the account signed in on this Mac.
/// Each limit opens a chart of the percentage left over time.
struct UsageSettings: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    /// Connections and first reads can still land shortly after the page opens; Claude's first read
    /// may also return nothing while its usage probe runs, so empty harnesses show as loading until then.
    @State private var settling = true

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 0) {
                plans
                limits(now: context.date)
                credits
            }
        }
        .task { await keepFresh() }
    }

    @ViewBuilder private var plans: some View {
        let harnesses = Harness.allCases.filter { UsageFormat.plan(store.usage[$0]?.plan, for: $0) != nil }
        if !harnesses.isEmpty {
            UsageSection("Your plan")
            ForEach(harnesses) { harness in
                HStack(spacing: 8) {
                    BrandMark.harness(harness, size: 13).foregroundStyle(.secondary)
                    Text(UsageFormat.plan(store.usage[harness]?.plan, for: harness) ?? "")
                    Spacer(minLength: 8)
                }.padding(.vertical, 12).accessibilityElement(children: .combine)
            }
            Spacer().frame(height: 28)
        }
    }

    @ViewBuilder private func limits(now: Date) -> some View {
        UsageSection("Plan limits")
        ForEach(Harness.allCases) { harness in
            HStack(spacing: 7) {
                BrandMark.harness(harness, size: 13)
                Text(harness.title).font(DesktopFont.font(size: 13, weight: .medium))
            }.padding(.top, 14).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                let limits = store.usage[harness].map { Self.limits($0, of: harness) } ?? []
                if limits.isEmpty {
                    status(harness).padding(.horizontal, LimitMeter.inset.width).padding(.vertical, LimitMeter.inset.height)
                } else {
                    ForEach(limits) { limit in LimitMeter(limit: limit, harness: harness, now: now) }
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelColor.sidebar, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(PanelColor.line) }
        }
        Spacer().frame(height: 36)
    }

    private static func limits(_ usage: AccountUsage, of harness: Harness) -> [UsageLimit] {
        func limit(_ id: String, _ title: String, _ window: AccountUsage.Window, slot: String) -> UsageLimit {
            UsageLimit(id: LimitHistory.id(id, window, slot: slot), title: title, window: window)
        }
        var limits: [UsageLimit] = []
        if let primary = usage.primary {
            limits.append(limit(harness.limitID, primary.label(default: "Short-term limit"), primary, slot: "primary"))
        }
        if let secondary = usage.secondary {
            limits.append(limit(harness.limitID, secondary.label(default: "Long-term limit"), secondary, slot: "secondary"))
        }
        for model in usage.models {
            if let primary = model.primary { limits.append(limit(model.id, model.title(primary), primary, slot: "primary")) }
            if let secondary = model.secondary { limits.append(limit(model.id, model.title(secondary), secondary, slot: "secondary")) }
        }
        return limits
    }

    @ViewBuilder private func status(_ harness: Harness) -> some View {
        // Connection state isn't published; `settling` and usage updates re-render this often enough.
        let connected = store.peers[harness] != nil || store.connecting[harness] != nil
        if !connected && !settling {
            HStack(spacing: 8) {
                Text("\(harness.title) isn’t connected.").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Open Connections") { navigation.settings = .connections }
            }
        } else if settling {
            LimitMeterSkeleton()
        } else {
            Text("\(harness.title) hasn’t reported usage limits for this account.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var credits: some View {
        let harnesses = Harness.allCases.filter { store.usage[$0]?.credits != nil }
        if !harnesses.isEmpty {
            UsageSection("Credits")
            ForEach(harnesses) { harness in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(UsageFormat.credits(store.usage[harness]?.credits ?? "")).monospacedDigit()
                        Text("\(harness.title) balance")
                            .font(DesktopFont.font(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func keepFresh() async {
        refresh()
        do {
            try await Task.sleep(for: .seconds(12))
            settling = false
            // `refreshUsageIfNeeded` throttles reads to one a minute per harness.
            while true {
                try await Task.sleep(for: .seconds(60))
                refresh()
            }
        } catch {
            // Cancelled when the page closes.
        }
    }

    private func refresh() {
        for harness in Harness.allCases { store.refreshUsageIfNeeded(harness) }
    }
}

private struct UsageLimit: Identifiable {
    /// Identifies the limit in `LimitHistory`.
    let id: String
    let title: String
    let window: AccountUsage.Window
}

/// One limit window: its name, time to reset, percent remaining and a meter. Clicking it opens its history below.
private struct LimitMeter: View {
    /// The space between the edge of the highlight and the meter.
    static let inset = CGSize(width: 10, height: 8)
    @Environment(\.desktopMotion) private var motion
    @State private var open = false
    let limit: UsageLimit
    let harness: Harness
    let now: Date
    private var title: String { limit.title }
    private var window: AccountUsage.Window { limit.window }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if open {
                LimitHistoryView(id: limit.id, harness: harness, now: now)
                    .padding(.horizontal, Self.inset.width).padding(.top, 10).padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }

    private var header: some View {
        let reset = UsageFormat.reset(window.reset, now: now)
        return Button { withAnimation(motion) { open.toggle() } } label: { meter(reset) }
            .buttonStyle(HoverButtonStyle())
            .azelHelp(window.reset.map { "Resets \($0.formatted(date: .abbreviated, time: .shortened))" } ?? title)
            .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
            .accessibilityAction { open.toggle() }
            .accessibilityLabel(title)
            .accessibilityValue(["\(window.remaining)% left", reset, open ? "Expanded" : "Collapsed"].compactMap { $0 }.joined(separator: ", "))
    }

    private func meter(_ reset: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(title).font(DesktopFont.font(size: 13, weight: .medium))
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }
            HStack {
                if let reset { Text(reset) }
                Spacer(minLength: 8)
                Text("\(window.remaining)% left").monospacedDigit()
            }.font(DesktopFont.font(size: 12)).foregroundStyle(.secondary)
            Capsule().fill(Color.primary.opacity(0.12)).frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(Color.primary.opacity(0.88))
                            .frame(width: proxy.size.width * CGFloat(window.remaining) / 100)
                    }
                }
                .padding(.top, 3)
        }
        .padding(.horizontal, Self.inset.width).padding(.vertical, Self.inset.height)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Two limit meters' geometry while a harness's first usage read is pending.
private struct LimitMeterSkeleton: View {
    var body: some View {
        Skeleton {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(0..<2, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 9) {
                        SkeletonBar(width: index == 0 ? 118 : 104, height: 9)
                        HStack {
                            SkeletonBar(width: index == 0 ? 132 : 150, height: 7)
                            Spacer(minLength: 8)
                            SkeletonBar(width: 52, height: 7)
                        }
                        SkeletonBar(height: 4).padding(.top, 2)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading usage")
    }
}

/// A section header for the account pages.
struct UsageSection: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(DesktopFont.font(size: 15, weight: .medium)).accessibilityAddTraits(.isHeader)
            Divider().opacity(0.55)
        }
    }
}

/// Text formatting for the Usage page, separated from views so it can be tested.
enum UsageFormat {
    private static let countdown: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        formatter.zeroFormattingBehavior = .dropAll
        return formatter
    }()

    // Mirrors `KnownPlan::display_name` in codex-rs/protocol/src/auth.rs.
    private static let codexPlans = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro (More)", "prolite": "Pro", "promax": "Pro (Max)",
        "team": "Team", "business": "Business", "self_serve_business_prolite": "Self Serve Business ProLite",
        "self_serve_business_usage_based": "Self Serve Business Usage Based", "ent26": "Enterprise",
        "enterprise": "Enterprise", "hc": "Enterprise", "enterprise_cbp_automation": "Enterprise (Automation)",
        "enterprise_cbp_usage_based": "Enterprise CBP Usage Based", "edu": "Edu", "education": "Edu",
        "edu_plus": "Edu Plus", "edu_pro": "Edu Pro", "sci": "Academic Researchers", "sci_plus": "Academic Researchers Plus",
    ]

    /// The provider plan name, e.g. "ChatGPT Plus".
    /// - Parameters:
    ///   - raw: The `planType` a harness reported, if any.
    ///   - harness: The harness that reported it.
    /// - Returns: A display name, or `nil` when no plan is known.
    static func plan(_ raw: String?, for harness: Harness) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw.lowercased() != "unknown" else { return nil }
        let tier = harness == .codex ? codexPlans[raw.lowercased()] : nil
        let name = tier ?? raw.replacingOccurrences(of: "_", with: " ").capitalized
        let provider = switch harness {
        case .codex: "ChatGPT"
        case .claude: "Claude"
        case .antigravity: "Google"
        }
        return "\(provider) \(name)"
    }

    /// Time until a window resets, e.g. "Resets in 4d 20h".
    /// - Parameters:
    ///   - reset: When the window resets, if reported.
    ///   - now: The reference time.
    /// - Returns: The countdown, or `nil` when no reset time is known.
    static func reset(_ reset: Date?, now: Date) -> String? {
        guard let reset else { return nil }
        let seconds = reset.timeIntervalSince(now)
        // The formatter rounds its last unit; a countdown must not overstate the time left.
        let unit: TimeInterval = seconds >= 86_400 ? 3_600 : 60
        guard seconds >= 60, let text = countdown.string(from: (seconds / unit).rounded(.down) * unit) else {
            return "Resets in less than a minute"
        }
        return "Resets in \(text)"
    }

    /// Sidebar meters show whole days and hours, even for short windows.
    static func meterReset(_ reset: Date, now: Date) -> String {
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return "Reset due" }
        guard seconds >= 3_600 else { return "Resets in <1h" }
        let hours = Int(seconds / 3_600)
        let days = hours / 24
        let remainder = hours % 24
        if days == 0 { return "Resets in \(hours)h" }
        if remainder == 0 { return "Resets in \(days)d" }
        return "Resets in \(days)d \(remainder)h"
    }

    /// A credit balance line, e.g. "62,500 credits remaining".
    static func credits(_ balance: String) -> String {
        switch balance {
        case "Unlimited": "Unlimited credits"
        case "1": "1 credit remaining"
        default: "\(balance) credits remaining"
        }
    }
}
