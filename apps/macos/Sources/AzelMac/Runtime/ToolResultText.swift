import Foundation

/// Build the same readable output for notifications and restored tool calls.
enum ToolResultText {
    static func output(_ raw: JSONObject) -> String {
        let result = raw["result"] as? JSONObject
        let content = result?["content"] as? [JSONObject] ?? raw["contentItems"] as? [JSONObject] ?? []
        var lines = content.compactMap { block in
            block["text"] as? String ?? (block["resource"] as? JSONObject)?["text"] as? String
        }
        if let error = raw["error"] as? JSONObject, let message = error["message"] as? String,
           !message.isEmpty, !lines.contains(message) {
            lines.append(message)
        }
        // Servers often provide structured data alongside a formatted
        // description. Only render it when it is the sole readable answer.
        if lines.allSatisfy(\.isEmpty), let value = result?["structuredContent"], !(value is NSNull) {
            if let text = value as? String { return text }
            if let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.fragmentsAllowed, .prettyPrinted, .withoutEscapingSlashes]) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func webAction(_ raw: JSONObject) -> (String, String) {
        let action = raw["action"] as? JSONObject
        let query = raw["query"] as? String ?? ""
        let url = action?["url"] as? String
        switch action?["type"] as? String {
        case "open_page": return ("Open page", url ?? query)
        case "find_in_page":
            let pattern = action?["pattern"] as? String ?? query
            return ("Find on page", [pattern, url].compactMap { $0 }.joined(separator: "\n"))
        default:
            if let queries = action?["queries"] as? [String], !queries.isEmpty {
                return ("Web search", queries.joined(separator: "\n"))
            }
            return ("Web search", action?["query"] as? String ?? query)
        }
    }
}
