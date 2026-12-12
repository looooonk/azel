import Foundation

/// The composer settings a chat's latest turn ran with.
struct ChatSettings: Codable, Equatable {
    var model: String
    var effort: String
    var fastMode: Bool
    var permission: String
    var planMode: Bool

    init(_ choices: ComposerChoices) {
        model = choices.model
        effort = choices.effort
        fastMode = choices.fastTier != nil
        permission = choices.permission
        planMode = choices.planMode
    }

    /// Gives `state` these settings. A mode `harness` lacks falls back to asking for approval.
    func apply(to state: ThreadViewState, harness: Harness) {
        state.model = model
        state.effort = effort
        state.fastMode = fastMode
        state.planMode = planMode
        let configured = harness == .codex && permission == ConfiguredPermissions.title
        state.permission = configured || harness.permissionModes.contains(permission) ? permission : HarnessDefaults().permission
        // Only the configuration's name is saved. Opening the chat reads the folder's configuration again.
        state.configuredPermissions = nil
    }
}

/// Each chat's latest turn settings, by chat ID, so a relaunch reopens a chat with them.
///
/// Neither runtime reports a stored chat's permissions until it is resumed, and resuming takes over a chat,
/// so reading one for display can't recover them.
actor ChatSettingsStore {
    private let file: URL?
    private var saved: [String: ChatSettings] = [:]
    /// Why the saved settings couldn't be read. The next save replaces the file.
    private var loadError: String?
    private var loaded = false
    private var dirty = false

    /// A missing URL keeps settings in memory for the life of the app.
    init(file: URL? = nil) {
        self.file = file
    }

    /// Warm the store alongside the first sidebar reads. A lookup or save
    /// before that task gets to run performs the same single read.
    @discardableResult
    func load() -> String? {
        guard !loaded, let file else { return loadError }
        loaded = true
        do {
            saved = try JSONDecoder().decode([String: ChatSettings].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Nothing has been saved yet.
        } catch {
            loadError = "Couldn’t read saved chat settings. \(error.localizedDescription)"
        }
        return loadError
    }

    /// The settings saved in Azel's desktop directory.
    @MainActor static func saved() -> ChatSettingsStore {
        ChatSettingsStore(file: DesktopStore.defaultWorkspace.deletingLastPathComponent()
            .appendingPathComponent("chat-settings.json"))
    }

    /// The settings the latest turn of the chat with ID `chat` ran with, if this app started one.
    func settings(for chat: String) -> ChatSettings? {
        load()
        return saved[chat]
    }

    /// Records the settings the latest turn of the chat with ID `chat` runs with.
    /// - Throws: `DesktopError` when the settings file can't be written.
    func save(_ settings: ChatSettings, for chat: String) throws {
        load()
        guard dirty || saved[chat] != settings else { return }
        saved[chat] = settings
        guard let file else { return }
        dirty = true
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(saved).write(to: file, options: .atomic)
            dirty = false
            loadError = nil
        } catch {
            throw DesktopError("Couldn’t save this chat’s settings. \(error.localizedDescription)")
        }
    }
}

@MainActor
extension DesktopStore {
    /// Records the settings a chat's turn runs with, which reopening the chat after a relaunch restores.
    func saveSettings(_ choices: ComposerChoices, of thread: DesktopSession) async {
        do { try await chatSettings.save(ChatSettings(choices), for: thread.id) }
        catch { notice = error.localizedDescription }
    }

    /// Reads again the folder configuration a restored chat last ran with, which a relaunch keeps only by name.
    /// Without one, the chat asks for approval.
    func resolveConfiguredPermissions(of session: DesktopSession, in state: ThreadViewState) async throws {
        guard state.permission == ConfiguredPermissions.title, state.configuredPermissions == nil else { return }
        state.permission = HarnessDefaults().permission
        state.configuredPermissions = try await configuredPermissions(in: session.cwd)
        if state.configuredPermissions != nil { state.permission = ConfiguredPermissions.title }
    }
}
