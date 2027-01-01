import Foundation

/// Captured only from a fresh thread/start response. Never infer newness from a blank name.
struct NewChatTitle {
    let provider: String?
    let model: String?
    let customProfile: String?

    init?(start: JSONObject, harness: Harness) {
        guard harness != .antigravity, let thread = start["thread"] as? JSONObject,
              thread["ephemeral"] as? Bool != true, !(thread["name"] is String),
              !(thread["parentThreadId"] is String), !(thread["forkedFromId"] is String),
              (thread["preview"] as? String ?? "").isEmpty,
              (thread["turns"] as? [JSONObject] ?? []).isEmpty else { return nil }
        provider = start["modelProvider"] as? String
        model = start["model"] as? String
        let profile = (start["activePermissionProfile"] as? JSONObject)?["id"] as? String
        customProfile = profile.flatMap { $0.hasPrefix(":") ? nil : $0 }
    }
}

/// An ephemeral Codex conversation, never inserted into the sidebar or transcript.
@MainActor
final class CodexTitleRequest {
    let target: String
    private var output: String?
    private var turn: String?
    private let result = AsyncStream<String>.makeStream()
    private(set) var cancelled = false

    init(target: String) { self.target = target }

    func cancel() {
        cancelled = true
        result.continuation.finish()
    }

    func receive(_ method: String, _ params: JSONObject) {
        if method == "item/completed", let item = params["item"] as? JSONObject,
           item["type"] as? String == "agentMessage" {
            turn = params["turnId"] as? String
            output = item["text"] as? String
        } else if method == "turn/completed" {
            if let completed = params["turn"] as? JSONObject, completed["status"] as? String == "completed",
               let turn, completed["id"] as? String == turn, let output, let title = Self.parse(output) {
                result.continuation.yield(title)
            }
            result.continuation.finish()
        } else if method == "thread/closed" { cancel() }
    }

    static func parse(_ text: String) -> String? {
        guard text.utf8.count <= 8192,
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)),
              let title = fields["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.unicodeScalars.count <= 36,
              title.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return title
    }

    func waitForTitle() async -> String? {
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            cancel()
        }
        defer { timeout.cancel() }
        // A fast model may already have finished before turn/start returned.
        for await title in result.stream { return title }
        return nil
    }

    // Match the TUI's temporary structured request isolation, including user-configured MCP servers.
    static func parameters(_ config: JSONObject, cwd: String, provider: String, model: String, customProfile: String? = nil) -> JSONObject {
        let disabled = ["apps", "code_mode", "code_mode_only", "context_management", "current_time_reminder",
                        "deferred_executor", "enable_fanout", "goals", "hooks", "image_generation", "memories",
                        "multi_agent", "multi_agent_v2", "plugins", "request_permissions_tool", "shell_snapshot",
                        "shell_tool", "standalone_web_search", "token_budget", "tool_suggest", "unified_exec", "view_image"]
        var overrides: JSONObject = ["web_search": "disabled",
            "cloud.skills.enabled": false, "skills.include_instructions": false,
            "tools.experimental_request_user_input.enabled": false, "tools.update_plan.enabled": false]
        for feature in disabled { overrides["features." + feature] = false }
        var servers: JSONObject = (config["mcp_servers"] as? JSONObject ?? [:]).mapValues { _ in ["enabled": false] }
        // A managed run adds this one by command-line flag. The override replaces that entry, so it must name a transport.
        if servers["azel_agents"] != nil { servers["azel_agents"] = ["enabled": false, "command": "/usr/bin/true"] as JSONObject }
        overrides["mcp_servers"] = servers
        var params: JSONObject = ["ephemeral": true, "threadSource": "thread_title", "cwd": cwd,
            "model": model, "modelProvider": provider, "runtimeWorkspaceRoots": [],
            "environments": [], "dynamicTools": [], "selectedCapabilityRoots": []]
        if let customProfile { params["permissions"] = customProfile }
        else {
            params["sandbox"] = "read-only"
            overrides["default_permissions"] = ":read-only"
        }
        params["config"] = overrides
        return params
    }
}

@MainActor
extension DesktopStore {
    func startTitle(_ pending: NewChatTitle, thread: DesktopSession, peer: RuntimePeer, prompt: String) {
        guard let state = threadStates[thread.id] else { return }
        // Keep the original subscription alive if the user switches chats mid-request.
        state.generatingTitle = true
        Task {
            defer {
                state.generatingTitle = false
                if let run = agentRuns[thread.id], run.awaitingTitle { run.advance() }
                if selected?.id != thread.id { releaseIfIdle(thread) }
            }
            let language = await Task.detached(priority: .utility) { TitleLanguage(prompt) }.value
            guard chatDefaults.automaticTitles else { return }
            if thread.harness == .claude {
                _ = try? await peer.request("thread/title/generate", [
                    "threadId": thread.threadID, "prompt": language.source, "languageCode": language.languageCode
                ])
            } else if thread.harness == .codex {
                try? await generateCodexTitle(pending, thread: thread, peer: peer, language: language)
            }
        }
    }

    private func generateCodexTitle(_ pending: NewChatTitle, thread: DesktopSession, peer: RuntimePeer, language: TitleLanguage) async throws {
        guard let provider = pending.provider, let original = pending.model else { return }
        let luna = provider == "openai" && catalog[.codex]?.contains { $0.id == "gpt-6-luna" } == true
        let settings = try await peer.request("config/read", ["cwd": thread.cwd, "includeLayers": false])
        guard let config = settings["config"] as? JSONObject else { return }
        let params = CodexTitleRequest.parameters(config, cwd: thread.cwd, provider: provider, model: luna ? "gpt-6-luna" : original,
                                                  customProfile: pending.customProfile)
        let opened = try await peer.request("thread/start", params, backgroundTimeout: 30)
        guard let temp = opened["thread"] as? JSONObject, temp["ephemeral"] as? Bool == true,
              let id = temp["id"] as? String, id != thread.threadID else { return }
        defer {
            titleRequests[id] = nil
            Task { _ = try? await peer.request("thread/unsubscribe", ["threadId": id]) }
        }
        if let profile = pending.customProfile {
            guard (opened["activePermissionProfile"] as? JSONObject)?["id"] as? String == profile else { return }
        } else {
            guard (opened["sandbox"] as? JSONObject)?["type"] as? String == "readOnly" else { return }
        }
        guard let title = try await suggestCodexTitle(language, target: thread.id, peer: peer, id: id, luna: luna) else { return }
        let read = try await peer.request("thread/read", ["threadId": thread.threadID, "includeTurns": false])
        guard let current = read["thread"] as? JSONObject, current["id"] as? String == thread.threadID,
              !(current["name"] is String), titleRequests[id]?.cancelled == false, chatDefaults.automaticTitles else { return }
        _ = try await peer.request("thread/name/set", ["threadId": thread.threadID, "name": title])
    }

    /// A retry is another turn in the same hidden thread. Each turn needs a fresh
    /// event stream, registered before turn/start in case it finishes immediately.
    func suggestCodexTitle(_ language: TitleLanguage, target: String, peer: RuntimePeer, id: String, luna: Bool) async throws -> String? {
        let schema: JSONObject = ["type": "object", "required": ["title"], "additionalProperties": false,
            "properties": ["title": ["type": "string", "minLength": 1, "maxLength": 36] as JSONObject]]
        for attempt in 0...1 {
            guard chatDefaults.automaticTitles else { return nil }
            let request = CodexTitleRequest(target: target)
            titleRequests[id] = request
            let prompt = language.prompt(attempt: attempt)
            var turn: JSONObject = ["threadId": id, "input": Self.turnInput(prompt, attachments: []), "outputSchema": schema]
            if luna { turn["effort"] = "low" }
            let started = try await peer.request("turn/start", turn, backgroundTimeout: 30)
            guard let title = await request.waitForTitle(), !request.cancelled else {
                if request.cancelled, let turnID = (started["turn"] as? JSONObject)?["id"] as? String {
                    _ = try? await peer.request("turn/interrupt", ["threadId": id, "turnId": turnID])
                }
                return nil
            }
            if !language.scriptMismatch(title) { return title }
        }
        return nil
    }
}
