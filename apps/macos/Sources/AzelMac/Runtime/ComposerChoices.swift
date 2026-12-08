import Foundation

/// Capture the user's settings once, before starting or resuming a thread asynchronously.
struct ComposerChoices {
    let harness: Harness
    let permission: String
    let model: String
    let effort: String
    let fastTier: String?
    var planMode = false
    var configured: ConfiguredPermissions?

    private var common: JSONObject {
        var values: JSONObject = [:]
        if !model.isEmpty { values["model"] = model }
        if harness.bridged {
            let modes = ["Plan mode": "plan", "Accept edits": "acceptEdits", "Approve for me": "auto",
                         "Full Access": "bypassPermissions"]
            values["permissionMode"] = planMode ? "plan" : modes[permission] ?? "default"
            if harness == .claude { values["fastMode"] = fastTier != nil }
            if !effort.isEmpty { values["effort"] = effort }
        } else {
            values["approvalPolicy"] = permission == "Full Access" ? "never" : "on-request"
            values["approvalsReviewer"] = permission == "Approve for me" ? "auto_review" : "user"
            values["serviceTier"] = fastTier ?? "default"
        }
        return values
    }

    var threadParameters: JSONObject {
        var values = common
        if harness == .codex {
            if let configured {
                configured.apply(to: &values, thread: true)
                return values
            }
            switch permission {
            case "Full Access": values["sandbox"] = "danger-full-access"
            case "Read only": values["sandbox"] = "read-only"
            default: values["sandbox"] = "workspace-write"
            }
        }
        return values
    }

    func turnParameters(roots: [String]) -> JSONObject {
        var values = common
        if harness == .codex {
            if !effort.isEmpty { values["effort"] = effort }
            if !model.isEmpty {
                let settings: JSONObject = ["model": model, "reasoning_effort": effort.isEmpty ? NSNull() : effort as Any,
                                            "developer_instructions": NSNull()]
                values["collaborationMode"] = ["mode": planMode ? "plan" : "default", "settings": settings] as JSONObject
            }
            if let configured {
                configured.apply(to: &values, thread: false)
                return values
            }
            let policy: JSONObject
            switch permission {
            case "Full Access": policy = ["type": "dangerFullAccess"]
            case "Read only": policy = ["type": "readOnly", "networkAccess": false]
            default:
                policy = ["type": "workspaceWrite", "writableRoots": roots, "networkAccess": false,
                          "excludeTmpdirEnvVar": false, "excludeSlashTmp": false]
            }
            values["sandboxPolicy"] = policy
        }
        return values
    }
}
