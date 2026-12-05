import SwiftUI

enum InspectorTab: Hashable, Identifiable {
    case agents, changes, sources, file(PreviewFile)

    var id: String {
        switch self {
        case .file(let file): "file-" + file.url.absoluteString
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

struct InspectorPages {
    var tabs: [InspectorTab] = []
    var selection: InspectorTab?
    var agentID: String?
    var repository: String?
    var gitRevision = 0
    var provider: String?
    var sourceAction: SourceAction?
    var visible = false
    var maximized = false

    mutating func open(_ tab: InspectorTab) {
        // Reopening the same file at a different line should navigate the existing tab.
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

@MainActor
final class InspectorNavigation: ObservableObject {
    @Published var pages = InspectorPages()
    @Published var summaryVisible = false
    @Published var addingTab = false
    private var chat: String?
    private var histories: [String: InspectorPages] = [:]
    private var recent: [String] = []

    func visit(chat next: String?) {
        guard chat != next else { return }
        if let chat {
            histories[chat] = pages
            recent.removeAll { $0 == chat }
            recent.append(chat)
            if recent.count > 64 { histories.removeValue(forKey: recent.removeFirst()) }
        }
        addingTab = false
        chat = next
        pages = next.flatMap { histories[$0] } ?? InspectorPages()
    }

    func showNewTabMenu() {
        if !pages.visible { pages.toggleVisibility() }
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
