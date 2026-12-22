import Foundation

extension ChatMessage {
    static func fromItem(_ raw: JSONObject) -> ChatMessage? {
        fromItem(raw, images: nil)
    }

    static func command(_ raw: JSONObject, parsed: CommandActions) -> ChatMessage? {
        guard let id = raw["id"] as? String else { return nil }
        let kind = ToolKind(actions: parsed.actions)
        let command = raw["command"] as? String
        let status = raw["status"] as? String
        // Claude Code and Antigravity report an image view as Read(path). A shell command
        // that happens to read the same path still needs its command output.
        if kind == .read, status == "completed", command?.hasPrefix("Read(") == true,
           parsed.assets.count == 1, var image = parsed.assets.first, image.isImage(cwd: "/") {
            image.mime = "image/unknown"
            return ChatMessage(id: id, role: .tool, text: raw["aggregatedOutput"] as? String ?? "",
                               title: "View image", toolKind: .image, assets: [image], toolStatus: status, rawCommand: command)
        }
        let title = kind.commandTitle(command ?? "Command", status: status, actions: parsed.actions)
        return ChatMessage(id: id, role: .tool, text: raw["aggregatedOutput"] as? String ?? "",
                           title: title, toolKind: kind, assets: parsed.assets,
                           toolStatus: status, rawCommand: command)
    }

    private static func fromItem(_ raw: JSONObject, images: [TranscriptAsset]?) -> ChatMessage? {
        guard let id = raw["id"] as? String, let type = raw["type"] as? String else { return nil }
        if type == "commandExecution" { return command(raw, parsed: CommandActions(raw)) }

        let role: MessageRole
        let title: String
        let text: String
        var originalInput: QueuedMessage?
        var arguments: String?
        var status = raw["status"] as? String
        var assets = images ?? TranscriptAsset.extract(from: raw)
        let kind = ToolKind(item: raw)
        switch type {
        case "userMessage":
            let original = raw["content"] as? [JSONObject] ?? []
            let blocks = original.filter { block in
                guard original.count > 1, let text = block["text"] as? String else { return true }
                return !text.hasPrefix("[Azel allocation]\nThe user selected Azel subagents for this request only.")
                    && !text.hasPrefix("[Azel allocation]\nNative and Azel delegation are disabled for this request.")
            }
            if let value = blocks.first?["text"] as? String, value.hasPrefix("[Azel coordination]\n") || value.hasPrefix("[Azel agent message #") {
                return ChatMessage(id: id, role: .tool, text: value, title: "Agent update", toolKind: .agent, toolStatus: "completed")
            }
            role = .user; title = "You"
            let input = blocks.compactMap { block -> String? in
                if ["localImage", "image", "inputImage", "input_image"].contains(block["type"] as? String) { return nil }
                if let url = ComposerAttachment.videoURL(block) { return "[Video: \(url.lastPathComponent)]" }
                if block["type"] as? String == "audio" { return "[Audio]" }
                if block["type"] as? String == "localAudio", let path = block["path"] as? String { return "[Audio: \(URL(fileURLWithPath: path).lastPathComponent)]" }
                if let text = block["text"] as? String { return TranscriptPresentation.userText(text) }
                return (block["path"] as? String) ?? (block["name"] as? String)
            }.joined(separator: "\n").nativeUTF8
            let manifest = TranscriptAttachmentPrompt(input)
            if manifest != nil || blocks.count > 1 || blocks.first?["type"] as? String != "text"
                || blocks.first.flatMap(ComposerAttachment.videoURL) != nil {
                originalInput = QueuedMessage(id: id, input: blocks)
            }
            if let prompt = manifest {
                text = prompt.request
                assets = prompt.attachments(including: assets)
            } else { text = input }
        case "agentMessage":
            role = .assistant; title = "Azel"; text = (raw["text"] as? String ?? "").nativeUTF8
        case "reasoning":
            return nil
        case "fileChange":
            role = .tool
            let paths = (raw["changes"] as? [JSONObject] ?? []).compactMap { $0["path"] as? String }
            title = paths.isEmpty ? "File changes" : "Edit " + paths.joined(separator: ", ")
            text = (raw["changes"] as? [JSONObject] ?? []).map {
                [$0["path"], $0["diff"]].compactMap { $0 as? String }.joined(separator: "\n")
            }.joined(separator: "\n\n")
        case "subAgentActivity", "collabAgentToolCall":
            role = .tool
            switch (raw["tool"] ?? raw["kind"]) as? String {
            case "spawnAgent", "spawn_agent", "started", "spawned": title = "Started working"
            case "completed", "closeAgent": title = "Finished working"
            case "interrupted": title = "Stopped working"
            case "wait", "waitAgent": title = "Waited for agents"
            default: title = "Agent activity"
            }
            text = [raw["agentPath"], raw["kind"], raw["tool"], raw["prompt"]].compactMap { $0 as? String }.joined(separator: " · ")
        case "plan":
            role = .assistant; title = "Plan"; text = (raw["text"] as? String ?? "").nativeUTF8
        case "mcpToolCall", "dynamicToolCall":
            role = .tool; title = [raw["server"], raw["namespace"], raw["tool"]].compactMap { $0 as? String }.joined(separator: " · ")
            if let input = raw["arguments"] as? String {
                arguments = input
            } else if let input = raw["arguments"],
                      let data = try? JSONSerialization.data(withJSONObject: input, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                arguments = String(decoding: data, as: UTF8.self)
            }
            text = ToolResultText.output(raw)
            if raw["success"] as? Bool == false || raw["error"] is JSONObject { status = "failed" }
        case "functionCallOutput":
            role = .tool
            title = [raw["namespace"], raw["name"]].compactMap { $0 as? String }.joined(separator: " · ")
            let content = raw["output"] as? [JSONObject] ?? []
            text = raw["output"] as? String ?? content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        case "webSearch":
            role = .tool
            (title, text) = ToolResultText.webAction(raw)
        case "imageGeneration":
            role = .tool; title = "Image generation"
            if let failure = raw["failure"] as? JSONObject {
                status = "failed"
                text = failure["type"] as? String == "usageLimitExceeded"
                    ? "Image generation limit reached." : "Image generation failed."
            } else { text = status ?? "" }
        case "imageView":
            role = .tool; title = "View image"
            text = raw["path"] as? String ?? ""
        default:
            role = .tool
            title = type.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).capitalized
            text = (raw["query"] ?? raw["text"] ?? raw["status"]) as? String ?? ""
        }
        var agents: [DesktopAgent] = []
        if kind == .agent {
            var activity = ConversationActivity()
            activity.record(raw)
            agents = activity.agents.values.sorted { $0.id < $1.id }
        }
        let sentAt = (raw["startedAtMs"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return ChatMessage(id: id, role: role, text: text, title: title, toolKind: kind,
                           assets: assets, toolStatus: role == .tool ? status : nil,
                           rawCommand: raw["command"] as? String, toolArguments: arguments, agents: agents, sentAt: role == .user ? sentAt : nil,
                           isAgentUpdate: type == "subAgentActivity", clientID: role == .user ? raw["clientId"] as? String : nil,
                           originalInput: originalInput)
    }

    /// The request `input` as the transcript shows it once the runtime reports it, under the client's `id`.
    static func outgoing(id: String, input: [JSONObject], images: [TranscriptAsset]? = nil) -> ChatMessage? {
        var message = fromItem(["id": id, "type": "userMessage", "content": input, "clientId": id], images: images)
        message?.sentAt = Date()
        return message
    }

    /// Older histories can omit both precise duration and timestamps.
    static func turnEnding(_ turn: JSONObject, observedStart: Date? = nil, speed: OutputSpeed? = nil, savedDuration: Int? = nil) -> [ChatMessage] {
        guard let id = turn["id"] as? String, let status = turn["status"] as? String,
              ["completed", "interrupted", "failed"].contains(status) else { return [] }
        var ending: [ChatMessage] = []
        if let error = turn["error"] as? JSONObject, let message = error["message"] as? String {
            ending.append(ChatMessage(id: "\(id)-error", role: .system, text: message, title: "Turn failed"))
        }
        func roundedSeconds(_ milliseconds: Int) -> Int {
            milliseconds / 1000 + (milliseconds % 1000 >= 500 ? 1 : 0)
        }
        let seconds: Int?
        if let milliseconds = turn["durationMs"] as? Int, milliseconds >= 0 {
            seconds = roundedSeconds(milliseconds)
        } else if let start = turn["startedAt"] as? Int, let end = turn["completedAt"] as? Int,
                  end >= start, !end.subtractingReportingOverflow(start).overflow {
            seconds = end - start
        } else if let savedDuration, savedDuration >= 0 {
            seconds = roundedSeconds(savedDuration)
        } else {
            seconds = observedStart.flatMap { Int(exactly: max(0, Date().timeIntervalSince($0)).rounded()) }
        }
        var labels: [String] = []
        if status != "completed" { labels.append(status.capitalized) }
        if let seconds {
            let time = switch seconds {
            case ..<60: "\(seconds)s"
            case ..<3600: String(format: "%dm %02ds", seconds / 60, seconds % 60)
            default: "\(seconds / 3600)h " + String(format: "%dm %02ds", seconds / 60 % 60, seconds % 60)
            }
            labels.append("Took " + time)
        }
        if let speed { labels.append(speed.label) }
        ending.append(ChatMessage(id: "\(id)-separator", role: .separator, text: labels.joined(separator: " · "), title: ""))
        return ending
    }
}

enum ToolKind: Equatable {
    case command, read, search, list, edit, image, web, agent, wait, other

    init(actions: [JSONObject]) {
        guard !actions.isEmpty else { self = .command; return }
        let types = actions.compactMap { $0["type"] as? String }
        guard let first = types.first, types.allSatisfy({ $0 == first }) else { self = .command; return }
        switch first {
        case "read": self = .read
        case "search": self = .search
        case "listFiles": self = .list
        default: self = .command
        }
    }

    init(item: JSONObject) {
        switch item["type"] as? String {
        case "commandExecution": self.init(actions: item["commandActions"] as? [JSONObject] ?? [])
        case "fileChange": self = .edit
        case "imageView", "imageGeneration": self = .image
        case "webSearch": self = .web
        case "collabAgentToolCall", "subAgentActivity": self = .agent
        case "sleep": self = .wait
        case "functionCallOutput", "mcpToolCall", "dynamicToolCall":
            switch (item["name"] ?? item["tool"]) as? String {
            case "exec", "exec_command", "write_stdin": self = .command
            case "view_image", "imagegen": self = .image
            case "apply_patch": self = .edit
            case "wait", "wait_agent": self = .wait
            case "spawn_agent", "send_message", "list_agents": self = .agent
            default: self = .other
            }
        default: self = .other
        }
    }

    func commandTitle(_ command: String, status: String?, actions: [JSONObject]) -> String {
        if let status, status == "failed" || status == "declined" {
            return "Command \(status) (\(command))"
        }
        guard actions.count == 1, let action = actions.first else { return command }
        switch self {
        case .read: return "Read " + (action["name"] as? String ?? command)
        case .search: return "Searched for " + (action["query"] as? String ?? command)
        case .list: return "Listed " + (action["path"] as? String ?? "files")
        default: return command
        }
    }

    var symbol: String {
        switch self {
        case .command: "terminal"
        case .read: "book"
        case .search: "magnifyingglass"
        case .list: "folder"
        case .edit: "pencil.line"
        case .image: "photo.on.rectangle"
        case .web: "globe"
        case .agent: "person.2"
        case .wait: "clock"
        case .other: "wrench.and.screwdriver"
        }
    }

    var summary: String {
        switch self {
        case .command: "Ran commands"
        case .read: "Read files"
        case .search: "Searched files"
        case .list: "Listed files"
        case .edit: "Edited files"
        case .image: "Image activity"
        case .web: "Searched the web"
        case .agent: "Agent activity"
        case .wait: "Waited"
        case .other: "Called tools"
        }
    }
}
