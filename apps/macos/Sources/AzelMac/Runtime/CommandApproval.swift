import Foundation

/// Describes the request the runtime actually sent. In particular, a managed
/// approval may carry a network destination without a shell command.
struct CommandApproval {
    let title: String
    let detail: String
    let choices: [String]

    init(method: String, params: JSONObject, source: Harness) {
        let kind = params["kind"] as? String
        var lines = [String]()
        if method == "item/fileChange/requestApproval" {
            title = "Allow file changes?"
            if let root = params["grantRoot"] as? String { lines.append("Requested write access under \(root)") }
        } else if let network = params["networkApprovalContext"] as? JSONObject, let host = network["host"] as? String {
            title = "Allow network access?"
            let scheme = network["protocol"] as? String
            lines.append(scheme.map { "\($0.uppercased()) · \(host)" } ?? host)
        } else if kind == "writeStdin" {
            title = "Allow input to this command?"
        } else if source.bridged, let id = params["approvalId"] as? String, id.hasPrefix("\(source.rawValue)-tool:") {
            title = "Allow this tool?"
            lines.append(String(id.dropFirst("\(source.rawValue)-tool:".count)))
        } else {
            title = "Allow this command?"
        }

        lines += [params["command"], params["reason"], params["cwd"]].compactMap { $0 as? String }
        if let extra = params["additionalPermissions"] as? JSONObject, !extra.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: extra, options: [.prettyPrinted, .sortedKeys]),
           let scope = String(data: data, encoding: .utf8) {
            lines.append("Additional permissions\n" + scope)
        }
        detail = lines.joined(separator: "\n\n")

        if let offered = params["availableDecisions"], !(offered is NSNull) {
            let supported = (offered as? [Any] ?? []).compactMap { $0 as? String }
            // Keep the familiar decline and one-time buttons in place. Never
            // manufacture a broader decision for older or human-only prompts.
            choices = ["decline", "accept", "acceptForSession", "cancel"].filter {
                supported.contains($0) && !($0 == "acceptForSession" && kind == "humanCommand")
            }
        } else {
            choices = ["decline", "accept"]
        }
    }
}
