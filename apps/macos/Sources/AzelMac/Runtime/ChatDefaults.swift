import Foundation

/// The composer settings a new chat starts with on one harness.
struct HarnessDefaults: Equatable {
    /// A model ID, or empty for the harness's recommended model.
    var model = ""
    /// A reasoning effort, or empty for the model's own default.
    var effort = ""
    var fastMode = false
    var permission = "Ask for approval"
}

/// The harness a new chat starts with, the settings each harness starts with, and the subagents every message gets.
struct ChatDefaults: Equatable {
    var harness: Harness = .codex
    var automaticTitles = true
    var agents = AgentPlan()
    private var settings: [Harness: HarnessDefaults] = [:]

    subscript(harness: Harness) -> HarnessDefaults {
        get { settings[harness] ?? HarnessDefaults() }
        set { settings[harness] = newValue == HarnessDefaults() ? nil : newValue }
    }
}

@MainActor
extension DesktopStore {
    /// Replaces the settings new chats start with, and carries the change into an unsent new chat.
    func updateChatDefaults(_ defaults: ChatDefaults) {
        let previous = chatDefaults
        chatDefaults = defaults
        guard selected == nil, !sending, !submitting else { return }
        if defaults.harness != previous.harness {
            useChatDefaults()
        } else if defaults[harness] != previous[harness] {
            useDefaults(of: harness)
        }
    }

    /// Starts the open draft with the default harness and that harness's settings.
    func useChatDefaults() {
        if harness != chatDefaults.harness {
            harness = chatDefaults.harness
            mentions = []
            goal = nil
        }
        useDefaults(of: harness)
    }

    /// Resets the composer to the settings new chats on `source` start with.
    func useDefaults(of source: Harness) {
        let defaults = chatDefaults[source]
        model = defaults.model
        effort = defaults.effort
        fastMode = defaults.fastMode
        permission = source.permissionModes.contains(defaults.permission) ? defaults.permission : HarnessDefaults().permission
        selectedPermissions = nil
        planMode = false
        applyCatalog()
        loadCatalogIfNeeded(source)
    }
}
