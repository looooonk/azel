import SwiftUI

enum InspectorTab: Hashable, Identifiable {
    case agents, changes, sources, file(PreviewFile)

    var id: String {
        switch self {
        case .file(let file): "file-" + file.id.absoluteString
        default: title
        }
    }

    var title: String {
        switch self {
        case .agents: "Subagents"
        case .changes: "Changes"
        case .sources: "Sources"
        case .file(let file): file.name
        }
    }

    @ViewBuilder var icon: some View {
        switch self {
        case .agents: Image(systemName: "person.2")
        case .changes: InspectorMark.branch
        case .sources: InspectorMark.sources
        case .file(let file): Image(systemName: file.isImage ? "photo" : "doc")
        }
    }
}

/// A running tool can acquire a result or turn into a link while its page is open.
struct SourceSelection: Equatable {
    let provider: String
    let actionID: String

    func action(in sources: ConversationSources) -> SourceAction? {
        sources.providers[provider]?.actions[actionID]
    }
}

struct InspectorPages {
    var tabs: [InspectorTab] = []
    var selection: InspectorTab?
    var agentID: String?
    var showsAgentMessages = false
    var repository: String?
    var gitRevision = 0
    private(set) var lineRequest = 0
    var provider: String?
    var sourceAction: SourceSelection?
    var visible = false
    var maximized = false

    mutating func open(_ tab: InspectorTab) {
        // Clicking the same link again must still navigate a tab scrolled elsewhere.
        if case .file(let file) = tab, file.line != nil { lineRequest += 1 }
        if let index = tabs.firstIndex(where: { $0.id == tab.id }) { tabs[index] = tab }
        else { tabs.append(tab) }
        selection = tab
        visible = true
    }

    mutating func close(_ tab: InspectorTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        if selection?.id == tab.id {
            selection = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)]
        }
        if tabs.isEmpty { visible = false; maximized = false }
    }

    mutating func toggleVisibility() {
        if visible { visible = false; maximized = false }
        else { open(selection ?? .changes) }
    }
}

enum InspectorWorkspace: Equatable {
    case chat(String)
    case draft(project: String?, directory: String)
}

@MainActor
@Observable
final class InspectorNavigation {
    var pages = InspectorPages()
    var summaryVisible = false
    var addingTab = false {
        didSet {
            if oldValue && !addingTab && pages.tabs.isEmpty {
                pages.visible = false
                pages.maximized = false
            }
        }
    }
    @ObservationIgnored private var workspace: InspectorWorkspace?
    @ObservationIgnored private var histories: [String: InspectorPages] = [:]
    @ObservationIgnored private var recent: [String] = []

    func visit(_ next: InspectorWorkspace, sendingDraft: Bool = false) {
        guard workspace != next else { return }
        let previous = workspace
        workspace = next
        addingTab = false
        if case .chat(let chat) = previous {
            histories[chat] = pages
            recent.removeAll { $0 == chat }
            recent.append(chat)
            if recent.count > 64 { histories.removeValue(forKey: recent.removeFirst()) }
        }
        if case .chat(let chat) = next {
            // The first send gives this draft a thread ID. Keep its open files in place.
            if sendingDraft, case .draft = previous { return }
            pages = histories[chat] ?? InspectorPages()
        } else {
            pages = InspectorPages()
        }
    }

    func showNewTabMenu() {
        pages.visible = true
        addingTab = true
    }

    func open(_ tab: InspectorTab, agent: String? = nil, provider: String? = nil) {
        if tab == .agents { pages.agentID = agent }
        if tab == .sources {
            pages.provider = provider
            pages.sourceAction = nil
        }
        pages.open(tab)
    }
}

private struct OpenTranscriptAgentKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

extension EnvironmentValues {
    var openTranscriptAgent: (String) -> Void {
        get { self[OpenTranscriptAgentKey.self] }
        set { self[OpenTranscriptAgentKey.self] = newValue }
    }
}
