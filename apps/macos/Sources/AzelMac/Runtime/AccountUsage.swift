import Foundation

/// The primary subscription bucket for one harness. Streamed updates can omit windows and account metadata.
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

    var primary: Window?
    var secondary: Window?
    var credits: String?
    var plan: String?

    var remaining: Int? { [primary?.remaining, secondary?.remaining].compactMap { $0 }.min() }

    init(_ raw: JSONObject, merging previous: Self? = nil) {
        primary = Window(raw["primary"]) ?? previous?.primary
        secondary = Window(raw["secondary"]) ?? previous?.secondary
        plan = raw["planType"] as? String ?? previous?.plan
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

    static func snapshot(_ raw: JSONObject?, before: Self?, current: Self?) -> Self? {
        guard let raw else { return before == current ? nil : current }
        var result = Self(raw)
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
            let details = buckets?[peer.harness.rawValue] ?? result["rateLimits"] as? JSONObject
            usage[peer.harness] = AccountUsage.snapshot(details, before: before, current: usage[peer.harness])
        } catch {
            if version == refreshVersion, usage[peer.harness] == before { usage[peer.harness] = nil }
        }
    }

    func receiveUsage(_ params: JSONObject, from harness: Harness) {
        guard let raw = params["rateLimits"] as? JSONObject else { return }
        // Model-specific Codex quotas must not replace the main subscription meter.
        if harness == .codex, let id = raw["limitId"] as? String, id != "codex" { return }
        usage[harness] = AccountUsage(raw, merging: usage[harness])
    }
}
