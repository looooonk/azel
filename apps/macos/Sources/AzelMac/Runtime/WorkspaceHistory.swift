import Foundation

/// A draft has no thread ID yet. Keep its composer state while it is in this window's history.
@MainActor
enum WorkspaceLocation {
    case chat(DesktopSession)
    case draft(Draft)

    struct Draft {
        let text: String
        let attachments: [ComposerAttachment]
        let directory: String
        let projectID: String?
        let choices: ComposerChoices
        let chosenAgents: AgentPlan?
        let fastMode: Bool
        let mentions: [ComposerPlugin]
        let goal: ComposerGoal?
    }

    init(_ store: DesktopStore) {
        if let chat = store.selected {
            self = .chat(chat)
        } else {
            self = .draft(Draft(text: store.draft, attachments: store.attachments,
                                directory: store.cwd, projectID: store.draftProjectID,
                                choices: store.composerChoices, chosenAgents: store.chosenAgents, fastMode: store.fastMode,
                                mentions: store.mentions, goal: store.goal))
        }
    }

    func open(in store: DesktopStore) {
        switch self {
        case .chat(let chat):
            store.open(store.sessionIndex[chat.id] ?? chat)
        case .draft(let draft):
            store.newChat(in: store.projects.first { $0.id == draft.projectID })
            store.setHarness(draft.choices.harness)
            store.cwd = draft.directory
            store.draft = draft.text
            store.chosenAgents = draft.chosenAgents
            store.attachments = draft.attachments
            store.mentions = draft.mentions
            store.goal = draft.goal
            store.model = draft.choices.model
            store.effort = draft.choices.effort
            store.fastMode = draft.fastMode
            store.planMode = draft.choices.planMode
            store.permission = draft.choices.permission
            store.selectedPermissions = draft.choices.configured
        }
    }
}
