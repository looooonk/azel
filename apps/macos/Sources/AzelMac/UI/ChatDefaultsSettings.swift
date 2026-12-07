import SwiftUI

/// The Configuration page: the harness and settings a new chat starts with.
struct ChatDefaultsSettings: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsHeading("New chats")
            SettingsRow("Harness", "The coding agent a new chat opens with. Each harness starts with its settings below.") {
                ChoiceMenu(value: Binding(get: { prefs.chatDefaults.harness.rawValue },
                                          set: { if let harness = Harness(rawValue: $0) { prefs.chatDefaults.harness = harness } }),
                           choices: Harness.allCases.map(\.rawValue), title: { Harness(rawValue: $0)?.title ?? $0 })
            }
            ForEach(Harness.allCases) { harness in HarnessDefaultsSection(harness: harness) }
        }
        .task { for harness in Harness.allCases { store.loadCatalogIfNeeded(harness) } }
    }
}

private struct HarnessDefaultsSection: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    let harness: Harness

    private var settings: HarnessDefaults { prefs.chatDefaults[harness] }
    private var models: [ModelChoice] { store.catalog[harness] ?? [] }
    private var recommended: ModelChoice? { models.first(where: \.isDefault) ?? models.first }
    /// The model a new chat gets: the chosen one while the harness still offers it, otherwise the recommended one.
    private var model: ModelChoice? { models.first { $0.id == settings.model } ?? recommended }

    var body: some View {
        SettingsHeading(harness.title)
        SettingsRow("Model", "Recommended follows \(harness.title) as new models arrive.") {
            ChoiceMenu(value: Binding(get: { settings.model }, set: chooseModel), choices: [""] + models.map(\.id),
                       title: modelTitle).disabled(models.isEmpty)
        }
        SettingsRow("Reasoning effort", "How much reasoning the model uses.") {
            let efforts = model?.efforts ?? []
            ChoiceMenu(value: binding(\.effort), choices: [""] + efforts, title: effortTitle).disabled(efforts.isEmpty)
        }
        SettingsRow("Fast mode", "Use the model’s faster service tier when it offers one.") {
            Toggle("Fast mode", isOn: binding(\.fastMode)).labelsHidden().disabled(model?.fastTier == nil)
        }
        SettingsRow("Permissions", "How \(harness.title) actions are approved.") {
            ChoiceMenu(value: binding(\.permission), choices: harness.permissionModes, title: PermissionPicker.label)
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
        guard !id.isEmpty else { return recommended.map { "Recommended (\($0.name))" } ?? "Recommended" }
        return models.first { $0.id == id }?.name ?? id
    }

    private func effortTitle(_ effort: String) -> String {
        guard effort.isEmpty else { return effortName(effort) }
        guard let standard = model?.defaultEffort, !standard.isEmpty else { return "Model default" }
        return "Model default (\(effortName(standard)))"
    }
}
