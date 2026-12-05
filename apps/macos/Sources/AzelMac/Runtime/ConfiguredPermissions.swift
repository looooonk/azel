import Foundation

/// The effective project configuration supplied by the Codex server, including layer precedence.
struct ConfiguredPermissions {
    static let title = "Custom (config.toml)"
    let approval: Any
    let reviewer: String
    let profile: String?
    let sandbox: String?
    let workspace: JSONObject

    init?(_ reply: JSONObject) {
        guard let config = reply["config"] as? JSONObject else { return nil }
        var named = config["default_permissions"] as? String
        let mode = config["sandbox_mode"] as? String
        if named != nil, mode != nil {
            for layer in reply["layers"] as? [JSONObject] ?? [] {
                guard layer["disabledReason"] as? String == nil, let values = layer["config"] as? JSONObject else { continue }
                if values["default_permissions"] is String { break }
                if values["sandbox_mode"] is String { named = nil; break }
            }
        }
        guard named != nil || ["read-only", "workspace-write", "danger-full-access"].contains(mode ?? "") else { return nil }
        if let granular = config["approval_policy"] as? JSONObject { approval = granular }
        else { approval = config["approval_policy"] as? String ?? "on-request" }
        reviewer = config["approvals_reviewer"] as? String ?? "user"
        profile = named
        sandbox = mode
        workspace = config["sandbox_workspace_write"] as? JSONObject ?? [:]
    }

    func apply(to fields: inout JSONObject, thread: Bool) {
        fields["approvalPolicy"] = approval
        fields["approvalsReviewer"] = reviewer
        if let profile { fields["permissions"] = profile; return }
        if thread {
            fields["sandbox"] = sandbox
            if sandbox == "workspace-write", !workspace.isEmpty {
                fields["config"] = ["sandbox_workspace_write": workspace]
            }
        } else {
            switch sandbox {
            case "read-only": fields["sandboxPolicy"] = ["type": "readOnly", "networkAccess": false] as JSONObject
            case "danger-full-access": fields["sandboxPolicy"] = ["type": "dangerFullAccess"]
            default:
                fields["sandboxPolicy"] = ["type": "workspaceWrite", "writableRoots": workspace["writable_roots"] as? [String] ?? [],
                                           "networkAccess": workspace["network_access"] as? Bool ?? false,
                                           "excludeTmpdirEnvVar": workspace["exclude_tmpdir_env_var"] as? Bool ?? false,
                                           "excludeSlashTmp": workspace["exclude_slash_tmp"] as? Bool ?? false] as JSONObject
            }
        }
    }
}

@MainActor
extension DesktopStore {
    func configuredPermissions(in directory: String) async throws -> ConfiguredPermissions? {
        let peer = try await connect(.codex)
        let reply = try await peer.request("config/read", ["cwd": directory, "includeLayers": true])
        return ConfiguredPermissions(reply)
    }
}
