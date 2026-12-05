import Foundation

struct ModelChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let efforts: [String]
    let defaultEffort: String
    let fastTier: String?
    let isDefault: Bool

    init?(_ data: JSONObject) {
        guard let id = (data["model"] as? String) ?? (data["id"] as? String),
              data["hidden"] as? Bool != true else { return nil }
        self.id = id
        name = Self.displayName(data["displayName"] as? String ?? id)
        let tiers = (data["serviceTiers"] as? [JSONObject] ?? []).compactMap { $0["id"] as? String }
        fastTier = ["priority", "fast"].first(where: tiers.contains)
        efforts = (data["supportedReasoningEfforts"] as? [JSONObject] ?? []).compactMap { $0["reasoningEffort"] as? String }
        defaultEffort = data["defaultReasoningEffort"] as? String ?? (efforts.contains("medium") ? "medium" : efforts.first ?? "")
        isDefault = data["isDefault"] as? Bool ?? false
    }

    static func displayName(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"(?i)^(GPT-[0-9]+(?:\.[0-9]+)*)-(Astra|Sol|Terra|Luna)\b"#,
                                 with: "$1 $2", options: .regularExpression)
    }

    private var version: [Int] {
        guard let range = name.range(of: #"[0-9]+(?:\.[0-9]+)*"#, options: .regularExpression) else { return [] }
        return name[range].split(separator: ".").compactMap { Int($0) }
    }

    private var familyRank: Int {
        let families = ["mythos", "fable", "opus", "sonnet", "haiku", "astra", "sol", "terra", "luna"]
        return families.firstIndex(where: name.lowercased().contains) ?? families.count
    }

    static func pickerOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.version != rhs.version { return rhs.version.lexicographicallyPrecedes(lhs.version) }
        if lhs.familyRank != rhs.familyRank { return lhs.familyRank < rhs.familyRank }
        return (lhs.name, lhs.id) < (rhs.name, rhs.id)
    }
}
