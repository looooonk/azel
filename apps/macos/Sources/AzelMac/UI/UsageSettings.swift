import SwiftUI

/// The Usage settings page: plan, limit windows and credits each harness reports for the account signed in on this Mac.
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
            UsageSection("Your plan", "Each harness uses the subscription of the account signed in on this Mac.")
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
        UsageSection("Plan limits", "Limits reported by each harness. They refresh while this page is open.")
        ForEach(Harness.allCases) { harness in
            HStack(spacing: 7) {
                BrandMark.harness(harness, size: 13)
                Text(harness.title).font(DesktopFont.font(size: 13, weight: .medium))
            }.padding(.top, 14).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 16) {
                let usage = store.usage[harness]
                if usage?.remaining == nil && usage?.models.isEmpty ?? true {
                    status(harness)
                } else {
                    if let primary = usage?.primary {
                        LimitMeter(title: primary.label(default: "Short-term limit"), window: primary, now: now)
                    }
                    if let secondary = usage?.secondary {
                        LimitMeter(title: secondary.label(default: "Long-term limit"), window: secondary, now: now)
                    }
                    ForEach(usage?.models ?? []) { limit in
                        if let primary = limit.primary { LimitMeter(title: limit.title(primary), window: primary, now: now) }
                        if let secondary = limit.secondary { LimitMeter(title: limit.title(secondary), window: secondary, now: now) }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelColor.sidebar, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(PanelColor.line) }
        }
        Spacer().frame(height: 36)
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
            UsageSection("Credits", "Credits keep a harness working after you reach a usage limit.")
            ForEach(harnesses) { harness in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(UsageFormat.credits(store.usage[harness]?.credits ?? "")).monospacedDigit()
                        Text(harnesses.count > 1 ? "\(harness.title) balance" : "Current balance")
                            .font(DesktopFont.font(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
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

/// One limit window: its name, time to reset, percent remaining and a meter.
private struct LimitMeter: View {
    let title: String
    let window: AccountUsage.Window
    let now: Date

    var body: some View {
        let reset = UsageFormat.reset(window.reset, now: now)
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(DesktopFont.font(size: 13, weight: .medium))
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
        .contentShape(Rectangle())
        .azelHelp(window.reset.map { "Resets \($0.formatted(date: .abbreviated, time: .shortened))" } ?? title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(["\(window.remaining)% left", reset].compactMap { $0 }.joined(separator: ", "))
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

/// A Usage page section header: a title, a one-line description and a rule.
private struct UsageSection: View {
    let title: String
    let detail: String
    init(_ title: String, _ detail: String) { self.title = title; self.detail = detail }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(DesktopFont.font(size: 15, weight: .medium)).accessibilityAddTraits(.isHeader)
            Text(detail).font(DesktopFont.font(size: 13)).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(.bottom, 11)
        Divider().opacity(0.55)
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
        let name = codexPlans[raw.lowercased()] ?? raw.replacingOccurrences(of: "_", with: " ").capitalized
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
