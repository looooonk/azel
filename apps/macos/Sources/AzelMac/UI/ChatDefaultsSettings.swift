import SwiftUI

/// The Configuration page: the harness and settings a new chat starts with.
struct ChatDefaultsSettings: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsHeading("New chats")
            SettingsRow("Harness", "The coding agent a new chat opens with.") {
                ChoiceMenu(value: Binding(get: { prefs.chatDefaults.harness.rawValue },
                                          set: { if let harness = Harness(rawValue: $0) { prefs.chatDefaults.harness = harness } }),
                           choices: Harness.allCases.map(\.rawValue), title: { Harness(rawValue: $0)?.title ?? $0 }, harness: Harness.init(rawValue:))
            }
            SettingsRow("Automatic chat titles", "Use a short background model request to name new Codex and Claude Code chats.") {
                Toggle("Automatic chat titles", isOn: Binding(get: { prefs.chatDefaults.automaticTitles },
                    set: { prefs.chatDefaults.automaticTitles = $0 })).labelsHidden()
            }
            AgentDefaultsSection()
            ForEach(Harness.allCases) { harness in HarnessDefaultsSection(harness: harness) }
        }
        .task { for harness in Harness.allCases { store.loadCatalogIfNeeded(harness) } }
    }
}

private struct AgentDefaultsSection: View {
    @Environment(DesktopPreferences.self) private var prefs
    @State private var open = false

    private var summary: String {
        let agents = prefs.chatDefaults.agents
        return agents.count > 0 ? "\(agents.policy) · \(agents.count)" : agents.policy
    }

    var body: some View {
        SettingsHeading("Subagents")
        SettingsRow("Default subagents", "The agents every message can use. Change them for a single message in the composer.") {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Text(summary).monospacedDigit()
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
                }.padding(.horizontal, 8).frame(minHeight: 25)
            }
            .buttonStyle(HoverButtonStyle(active: open)).accessibilityLabel("Default subagents, \(summary)")
            .azelPopup(isPresented: $open, edge: .below, trailing: true) {
                AgentPicker(plan: Bindable(prefs).chatDefaults.agents, scope: .defaults)
            }
        }
    }
}

private struct HarnessDefaultsSection: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    let harness: Harness

    private var settings: HarnessDefaults { prefs.chatDefaults[harness] }
    private var models: [ModelChoice] { store.catalog[harness] ?? [] }
    private var recommended: ModelChoice? { models.first(where: \.isDefault) ?? models.first }
    /// The model a new chat gets: the chosen one while the harness still offers it, otherwise the recommended one.
    private var model: ModelChoice? { models.first { $0.id == settings.model } ?? recommended }

    var body: some View {
        SettingsHeading(harness.title, harness: harness)
        SettingsRow("Model") {
            ChoiceMenu(value: Binding(get: { model?.id ?? "" }, set: chooseModel), choices: models.map(\.id),
                       width: 340, title: modelTitle).disabled(models.isEmpty)
        }
        SettingsRow("Reasoning effort") {
            let efforts = model?.efforts ?? []
            ChoiceMenu(value: binding(\.effort), choices: [""] + efforts, width: 252, title: effortTitle).disabled(efforts.isEmpty)
        }
        SettingsRow("Fast mode") {
            Toggle("Fast mode", isOn: binding(\.fastMode)).labelsHidden().disabled(model?.fastTier == nil)
        }
        SettingsRow("Permissions") {
            ChoiceMenu(value: binding(\.permission), choices: harness.permissionModes)
        }
    }

    private func binding<Value>(_ field: WritableKeyPath<HarnessDefaults, Value>) -> Binding<Value> {
        Binding(get: { settings[keyPath: field] }, set: { prefs.chatDefaults[harness][keyPath: field] = $0 })
    }

    private func chooseModel(_ id: String) {
        var next = settings
        next.model = id
        // Keep only what the new model supports, as the composer does when switching models.
        let choice = models.first { $0.id == id } ?? recommended
        if choice?.efforts.contains(next.effort) != true { next.effort = "" }
        if choice?.fastTier == nil { next.fastMode = false }
        prefs.chatDefaults[harness] = next
    }

    private func modelTitle(_ id: String) -> String {
        guard !id.isEmpty else { return store.catalog[harness] == nil && !store.catalogFailures.contains(harness) ? "Loading…" : "No models available" }
        return models.first { $0.id == id }?.name ?? id
    }

    private func effortTitle(_ effort: String) -> String {
        guard effort.isEmpty else { return effortName(effort) }
        guard let standard = model?.defaultEffort, !standard.isEmpty else { return "Model default" }
        return "Model default (\(effortName(standard)))"
    }
}
