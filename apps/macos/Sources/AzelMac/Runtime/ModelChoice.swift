import Foundation

struct ModelChoice: Identifiable, Equatable {
    let id: String
    let resolvedID: String
    let name: String
    let efforts: [String]
    let defaultEffort: String
    let fastTier: String?
    let inputModalities: Set<String>
    let isDefault: Bool
    /// Antigravity's orchestrators hand work to agents of their own, so they can't serve as a subagent.
    var orchestrates: Bool { id.lowercased().contains("orchestrator") }
    private let version: [Int]
    private let familyRank: Int

    init?(_ data: JSONObject) {
        guard let id = (data["model"] as? String) ?? (data["id"] as? String),
              data["hidden"] as? Bool != true else { return nil }
        inputModalities = Set(data["inputModalities"] as? [String] ?? ["text", "image"])
        self.id = id
        resolvedID = data["resolvedModel"] as? String ?? id
        name = Self.displayName(data["displayName"] as? String ?? id)
        // Compute the sort keys once. Repeating the regular expression
        // and case folding at every comparison stalls large catalogs.
        if let range = name.range(of: #"[0-9]+(?:\.[0-9]+)*"#, options: .regularExpression) {
            version = name[range].split(separator: ".").compactMap { Int($0) }
        } else {
            version = []
        }
        let families = ["mythos", "fable", "opus", "sonnet", "haiku", "astra", "sol", "terra", "luna"]
        familyRank = families.firstIndex(where: name.lowercased().contains) ?? families.count

        let tiers = (data["serviceTiers"] as? [JSONObject] ?? []).compactMap { $0["id"] as? String }
        fastTier = ["priority", "fast"].first(where: tiers.contains)
        efforts = (data["supportedReasoningEfforts"] as? [JSONObject] ?? []).compactMap { $0["reasoningEffort"] as? String }
        defaultEffort = data["defaultReasoningEffort"] as? String ?? (efforts.contains("medium") ? "medium" : efforts.first ?? "")
        isDefault = data["isDefault"] as? Bool ?? false
    }

    static func displayName(_ raw: String) -> String {
        // Antigravity 1.6 reports an unversioned label and expects gemini-helium on the wire.
        if ["gemini-helium", "gemini helium"].contains(raw.lowercased()) { return "Gemini Helium" }
        return raw.replacingOccurrences(of: #"(?i)^(GPT-[0-9]+(?:\.[0-9]+)*)-(Astra|Sol|Terra|Luna)\b"#,
                                        with: "$1 $2", options: .regularExpression)
    }

    /// History can contain retired model IDs as well as display names with a thinking level.
    static func historyName(_ raw: String) -> String {
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercase = label.lowercased()
        guard let brand = lowercase.split(whereSeparator: { $0 == "-" || $0.isWhitespace }).first else { return label }

        // Codex Max is a distinct model. Other trailing levels describe the same model.
        var base = label
        if !lowercase.hasSuffix("codex-max") && !lowercase.hasSuffix("codex max") {
            base = label.replacingOccurrences(
                of: #"(?i)[\s(-]+(?:minimal|none|low|medium|extra[ -]?high|xhigh|high|ultra(?:code)?|persistent|max)\)?$"#,
                with: "", options: .regularExpression)
        }
        guard ["gpt", "claude", "gemini", "codex"].contains(brand) else { return base }
        if brand == "claude" {
            // Join the version components while keeping dated snapshots distinguishable.
            base = base.replacingOccurrences(of: #"\b(\d{1,2})-(\d{1,2})\b"#, with: "$1.$2", options: .regularExpression)
        }
        let words = base.split(whereSeparator: { $0 == "-" || $0.isWhitespace })
        if brand == "gpt", words.count > 1 {
            let title = "GPT-" + words[1].lowercased()
            return ([title] + words.dropFirst(2).map { $0.capitalized }).joined(separator: " ")
        }
        let name = words.map { $0.capitalized }.joined(separator: " ")
        return brand == "gemini" ? displayName(name) : name
    }

    static func pickerOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.version != rhs.version { return rhs.version.lexicographicallyPrecedes(lhs.version) }
        if lhs.familyRank != rhs.familyRank { return lhs.familyRank < rhs.familyRank }
        return (lhs.name, lhs.id) < (rhs.name, rhs.id)
    }
}
