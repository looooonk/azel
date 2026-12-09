import Foundation

/// The main usage bucket for one harness, and any limits on other models' usage.
/// Streamed updates can omit windows and account metadata.
struct AccountUsage: Equatable {
    struct Window: Equatable {
        let remaining: Int
        let minutes: Int?
        let reset: Date?

        init?(_ raw: Any?) {
            guard let data = raw as? JSONObject, let used = data["usedPercent"] as? NSNumber else { return nil }
            remaining = 100 - min(100, max(0, used.intValue))
            minutes = data["windowDurationMins"] as? Int
            reset = (data["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        }

        func label(default fallback: String) -> String {
            guard let minutes, minutes > 0 else { return fallback }
            switch minutes {
            case 1440: return "Daily limit"
            case 10080: return "Weekly limit"
            case _ where minutes.isMultiple(of: 1440): return "\(minutes / 1440)-day limit"
            case _ where minutes.isMultiple(of: 60): return "\(minutes / 60)-hour limit"
            default: return "\(minutes)-minute limit"
            }
        }
    }

    /// A limit on one model's usage, such as Claude's weekly Fable limit, which also counts toward the main bucket,
    /// or on one of Antigravity's other groups of models, which doesn't.
    struct ModelLimit: Equatable, Identifiable {
        let id: String
        let name: String
        let primary: Window?
        let secondary: Window?

        init?(_ raw: JSONObject) {
            guard let id = raw["limitId"] as? String, let name = raw["limitName"] as? String else { return nil }
            primary = Window(raw["primary"])
            secondary = Window(raw["secondary"])
            guard primary != nil || secondary != nil else { return nil }
            self.id = id
            self.name = name
        }

        /// A window's name, e.g. "Fable weekly limit".
        func title(_ window: Window) -> String { AccountUsage.title(window, of: name) }
    }

    var primary: Window?
    var secondary: Window?
    var credits: String?
    var plan: String?
    /// The main bucket's name as the harness reports it, e.g. "Gemini". Shown only where `Harness.namesMainLimits`.
    var name: String?
    /// Sorted by name.
    var models: [ModelLimit]

    /// What's left of the main bucket. Model limits don't count, so the sidebar meter tracks overall usage.
    var remaining: Int? { [primary?.remaining, secondary?.remaining].compactMap { $0 }.min() }

    init(_ raw: JSONObject, merging previous: Self? = nil) {
        models = previous?.models ?? []
        primary = Window(raw["primary"]) ?? previous?.primary
        secondary = Window(raw["secondary"]) ?? previous?.secondary
        plan = raw["planType"] as? String ?? previous?.plan
        name = raw["limitName"] as? String ?? previous?.name
        if let value = raw["credits"] as? JSONObject {
            if value["unlimited"] as? Bool == true {
                credits = "Unlimited"
            } else if let balance = value["balance"] as? String, let amount = Decimal(string: balance, locale: Locale(identifier: "en_US_POSIX")) {
                credits = amount.formatted()
            } else {
                credits = value["hasCredits"] as? Bool == false ? "0" : nil
            }
        } else { credits = previous?.credits }
    }

    /// A main-bucket window's name: after its models where the harness names them, e.g. "Gemini 5-hour limit".
    func title(_ window: Window, for harness: Harness, default fallback: String) -> String {
        guard harness.namesMainLimits, let name else { return window.label(default: fallback) }
        return Self.title(window, of: name)
    }

    private static func title(_ window: Window, of name: String) -> String {
        "\(name) \(window.label(default: "Limit").lowercased())"
    }

    /// Replaces the model limit with the same ID, or adds it.
    mutating func receive(_ limit: ModelLimit) {
        models = Self.sorted(models.filter { $0.id != limit.id } + [limit])
    }

    /// The model limits in a harness's limits by ID, leaving out its main bucket.
    static func models(in buckets: [String: JSONObject]?, besides mainID: String) -> [ModelLimit] {
        sorted((buckets ?? [:]).filter { $0.key != mainID }.values.compactMap(ModelLimit.init))
    }

    private static func sorted(_ models: [ModelLimit]) -> [ModelLimit] {
        models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func snapshot(_ raw: JSONObject?, models: [ModelLimit] = [], before: Self?, current: Self?) -> Self? {
        guard let raw else { return before == current ? nil : current }
        var result = Self(raw)
        let streamed = current?.models ?? []
        result.models = streamed == (before?.models ?? []) ? models : streamed
        if current?.primary != before?.primary { result.primary = current?.primary }
        if current?.secondary != before?.secondary { result.secondary = current?.secondary }
        if current?.plan != before?.plan { result.plan = current?.plan }
        if current?.credits != before?.credits { result.credits = current?.credits }
        return result
    }
}

@MainActor
extension DesktopStore {
    func refreshUsageIfNeeded(_ harness: Harness) {
        guard let peer = peers[harness], Date().timeIntervalSince(usageReadAt[harness] ?? .distantPast) >= 60 else { return }
        Task { await fetchUsage(peer, version: refreshVersion) }
    }

    func fetchUsage(_ peer: RuntimePeer, version: Int) async {
        // A first Claude read can return null while its ephemeral CLI usage probe runs.
        // If an event wins that race, retain it.
        usageReadAt[peer.harness] = Date()
        let before = usage[peer.harness]
        do {
            let result = try await peer.request("account/rateLimits/read", ["excludeResetCreditDetails": true])
            guard version == refreshVersion else { return }
            let buckets = result["rateLimitsByLimitId"] as? [String: JSONObject]
            let details = buckets?[peer.harness.limitID] ?? result["rateLimits"] as? JSONObject
            let models = peer.harness.showsOtherLimits ? AccountUsage.models(in: buckets, besides: peer.harness.limitID) : []
            usage[peer.harness] = AccountUsage.snapshot(details, models: models, before: before, current: usage[peer.harness])
        } catch {
            if version == refreshVersion, usage[peer.harness] == before { usage[peer.harness] = nil }
        }
    }

    func receiveUsage(_ params: JSONObject, from harness: Harness) {
        guard let raw = params["rateLimits"] as? JSONObject else { return }
        let id = raw["limitId"] as? String
        if id == nil || id == harness.limitID {
            usage[harness] = AccountUsage(raw, merging: usage[harness])
        } else if harness.showsOtherLimits, let limit = AccountUsage.ModelLimit(raw) {
            // Other limits must not replace the main meter.
            var current = usage[harness] ?? AccountUsage([:])
            current.receive(limit)
            usage[harness] = current
        }
    }
}
