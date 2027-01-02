import Foundation

/// What a tool group shows for its calls, apart from how it lays out.
///
/// The header and the unfolded rows both name the group's agents, so a group makes this once each time it updates.
/// What only some groups show is worked out when read.
struct ToolGroupPresentation {
    let calls: [ChatMessage]
    let summary: ToolSummary
    /// The agents the calls concern, each once, in the order they first appear.
    let agents: [DesktopAgent]
    /// What the agents did, when every call concerns agents: started if any call says so, finished if all do.
    let agentAction: String?

    init(_ calls: [ChatMessage]) {
        self.calls = calls
        summary = ToolSummary(calls)
        var seen = Set<String>()
        agents = calls.flatMap(\.agents).filter { seen.insert($0.id).inserted }
        agentAction = agents.isEmpty ? nil : Self.agentAction(calls)
    }

    /// The agents' action once every call has finished, which replaces the tool icon and the calls' own rows.
    var finishedAgentAction: String? { summary.progress == .finished ? agentAction : nil }

    /// Whether every call shows an image, so the group unfolds to the images alone.
    var isGallery: Bool {
        calls.allSatisfy { $0.hasImageOutput && $0.toolStatus != "failed" && $0.toolStatus != "declined" }
    }

    /// The images and files the unfolded group shows below its calls.
    var media: [TranscriptAsset] {
        var ids = Set<String>()
        return calls.flatMap { call in
            call.assets.filter { asset in
                // Separate views of the same path can show different screenshots.
                if call.toolKind == .image { return true }
                return (asset.mime.hasPrefix("image/") || call.toolKind == .other) && ids.insert(asset.id).inserted
            }
        }
    }

    /// The group's one-line header.
    var title: String {
        if let counts = summary.counts { return counts }
        if summary.progress == .running { return runningTitle }
        if let agentAction { return agents.map(\.displayName).formatted(.list(type: .and)) + " " + agentAction }
        if calls.count == 1 { return Self.settledTitle(calls[0]) }
        var kinds: [ToolKind] = []
        for call in calls where !kinds.contains(call.toolKind) { kinds.append(call.toolKind) }
        if kinds == [.image] { return "Viewed \(calls.count) images" }
        return kinds.enumerated().map { index, kind in
            index == 0 ? kind.summary : kind.summary.lowercased()
        }.joined(separator: ", ")
    }

    private var runningTitle: String {
        switch summary.kind {
        case .command: calls.count == 1 ? "Running a command" : "Running commands"
        case .read: "Reading a file"
        case .search: "Searching files"
        case .list: "Listing files"
        case .edit: "Editing files"
        case .web: "Searching the web"
        case .image: "Working with an image"
        case .wait: "Waiting"
        case .agent: "Agent tool running"
        case .other: calls[0].title.isEmpty ? "Running a tool" : "Running " + calls[0].title
        }
    }

    /// The header of a group of one call that is no longer running.
    private static func settledTitle(_ call: ChatMessage) -> String {
        if call.toolStatus == "declined" { return "Tool call declined" }
        if call.progress == .stopped { return "Tool call stopped" }
        if call.toolStatus == "failed" {
            switch call.toolKind {
            case .read: return "File read failed"
            case .command: return "Command failed"
            case .search, .web: return "Search failed"
            case .list: return "Could not list files"
            case .edit: return "Edit failed"
            default: return call.title.isEmpty ? "Tool call failed" : call.title + " failed"
            }
        }
        switch call.toolKind {
        case .image: return call.assets.contains(where: \.generatedImage) ? "Generated an image" : "Viewed an image"
        case .read: return "Read a file"
        case .command: return "Ran a command"
        default: return call.toolTitle
        }
    }

    private static func agentAction(_ calls: [ChatMessage]) -> String? {
        guard calls.allSatisfy({ $0.toolKind == .agent }) else { return nil }
        if calls.contains(where: { $0.title == "Started working" }) { return "started working" }
        if calls.allSatisfy({ $0.title == "Finished working" }) { return "finished working" }
        return nil
    }
}

extension ChatMessage {
    /// A tool call's own title, or what its kind of tool does.
    var toolTitle: String { title.isEmpty ? toolKind.summary : title }
}
