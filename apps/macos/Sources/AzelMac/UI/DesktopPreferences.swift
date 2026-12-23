import AppKit
import SwiftUI

enum DesktopAction: String, CaseIterable, Identifiable {
    case newChat, openFolder, search, previousUnreadOrActive, nextUnreadOrActive, sidebar, composer, refresh, settings
    var id: Self { self }

    var changesChat: Bool {
        switch self {
        case .newChat, .openFolder, .previousUnreadOrActive, .nextUnreadOrActive: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .newChat: "New chat"
        case .openFolder: "Open folder"
        case .search: "Search chats"
        case .previousUnreadOrActive: "Previous unread or active chat"
        case .nextUnreadOrActive: "Next unread or active chat"
        case .sidebar: "Toggle sidebar"
        case .composer: "Focus message"
        case .refresh: "Refresh chats"
        case .settings: "Open settings"
        }
    }

    var defaultBinding: String {
        switch self {
        case .newChat: "cmd+n"
        case .openFolder: "cmd+o"
        case .search: "cmd+k"
        case .previousUnreadOrActive: "cmd+shift+↑"
        case .nextUnreadOrActive: "cmd+shift+↓"
        case .sidebar: "cmd+shift+s"
        case .composer: "cmd+l"
        case .refresh: "cmd+r"
        case .settings: "cmd+,"
        }
    }
}

struct Shortcut: Equatable {
    let value: String
    var parts: [String] { value.components(separatedBy: "+") }
    private static let arrows: [String: KeyEquivalent] = ["↑": .upArrow, "↓": .downArrow]
    var key: KeyEquivalent {
        let name = parts.last ?? " "
        return Self.arrows[name] ?? KeyEquivalent(Character(name))
    }
    var modifiers: EventModifiers {
        var flags: EventModifiers = []
        if parts.contains("cmd") { flags.insert(.command) }
        if parts.contains("ctrl") { flags.insert(.control) }
        if parts.contains("opt") { flags.insert(.option) }
        if parts.contains("shift") { flags.insert(.shift) }
        return flags
    }
    private static let modifierGlyphs = [("ctrl", "⌃"), ("opt", "⌥"), ("shift", "⇧"), ("cmd", "⌘")]
    /// The shortcut as macOS menus show it: modifiers in ⌃⌥⇧⌘ order, whatever order they were stored in, then the key ("⇧⌘S").
    var label: String {
        let glyphs = Self.modifierGlyphs.filter { parts.contains($0.0) }.map { $0.1 }
        let keys = parts.filter { part in !Self.modifierGlyphs.contains { $0.0 == part } }.map { $0.uppercased() }
        return (glyphs + keys).joined()
    }
    init(_ value: String) { self.value = value }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard flags.contains(.command) || flags.contains(.control) || flags.contains(.option),
              let input = event.charactersIgnoringModifiers?.lowercased(), input.count == 1,
              let character = input.first else { return nil }
        let key: String
        if let arrow = Self.arrows.first(where: { $0.value.character == character }) {
            key = arrow.key
        } else {
            guard let ascii = character.asciiValue, (33..<127).contains(ascii), input != "+" else { return nil }
            key = input
        }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("opt") }
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.shift) { parts.append("shift") }
        parts.append(key)
        value = parts.joined(separator: "+")
    }
}

@MainActor
@Observable
final class DesktopPreferences {
    private var values: [String: String]
    private(set) var fileError: String?
    /// The last decoded sidebar options and the stored text they came from. Views read them on every update.
    @ObservationIgnored private var decodedSidebarOptions: (source: String?, options: SidebarOptions)?
    let directory: URL
    private let file: URL

    init(directory: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configured = ProcessInfo.processInfo.environment["AZEL_HOME"]
        let base = configured.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? home.appendingPathComponent(".azel", isDirectory: true)
        self.directory = directory ?? base.appendingPathComponent("desktop", isDirectory: true)
        file = self.directory.appendingPathComponent("preferences.json")
        values = [:]
        defer { publishTheme() }
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
            let obsolete = ["displayName", "avatar", "personalGreeting"]
            if obsolete.contains(where: { values[$0] != nil }) {
                for key in obsolete { values.removeValue(forKey: key) }
                persist()
            }
            migrateLegacyAccent()
            migrateStandardColors()
        } catch {
            fileError = "Couldn’t read desktop preferences. \(error.localizedDescription)"
        }
    }

    private func write(_ key: String, _ value: String?) {
        values[key] = value
        persist()
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(values).write(to: file, options: .atomic)
            fileError = nil
        } catch {
            fileError = "Couldn’t save desktop preferences. \(error.localizedDescription)"
        }
    }

    var appearance: String {
        get { values["appearance"] ?? "System" }
        set { write("appearance", newValue) }
    }
    var colorScheme: ColorScheme? {
        switch appearance { case "Light": .light; case "Dark": .dark; default: nil }
    }
    /// The active theme's accent in whichever color mode draws it.
    var accent: Color { PanelColor.accent }
    var sendKey: String {
        get { values["sendKey"] ?? "Return" }
        set { write("sendKey", newValue) }
    }
    /// Chat messages follow the interface font unless a typeface was chosen explicitly.
    var conversationTypeface: ConversationTypeface {
        // Older builds saved "System" when resetting appearance, which now means the default.
        get { values["font"].flatMap(ConversationTypeface.init(rawValue:)) ?? .interface }
        set { write("font", newValue == .interface ? nil : newValue.rawValue) }
    }
    var textSize: Double {
        get { min(20, max(12, Double(values["textSize"] ?? "") ?? 15)) }
        set { write("textSize", String(newValue)) }
    }
    var defaultDirectory: String {
        get { values["defaultDirectory"] ?? directory.appendingPathComponent("workspace", isDirectory: true).path }
        set { write("defaultDirectory", newValue) }
    }
    var followReplies: Bool {
        get { values["followReplies"] != "off" }
        set { write("followReplies", newValue ? "on" : "off") }
    }
    var expandedImages: Bool {
        get { values["expandedImages"] != "off" }
        set { write("expandedImages", newValue ? nil : "off") }
    }
    var expandedTools: Bool {
        get { values["expandedTools"] == "on" }
        set { write("expandedTools", newValue ? "on" : "off") }
    }
    var reduceMotion: Bool {
        get { values["reduceMotion"] == "on" }
        set { write("reduceMotion", newValue ? "on" : "off") }
    }
    /// The harness and composer settings new chats start with.
    var chatDefaults: ChatDefaults {
        get {
            var defaults = ChatDefaults()
            defaults.automaticTitles = values["newChat.automaticTitles"] != "off"
            defaults.agents = AgentPlan.stored(values["newChat.agents"])
            defaults.harness = values["newChat.harness"].flatMap(Harness.init(rawValue:)) ?? defaults.harness
            for harness in Harness.allCases {
                let key = "newChat.\(harness.rawValue)."
                var settings = HarnessDefaults()
                settings.model = values[key + "model"] ?? settings.model
                settings.effort = values[key + "effort"] ?? settings.effort
                settings.fastMode = values[key + "fastMode"] == "on"
                if let mode = values[key + "permission"], harness.permissionModes.contains(mode) { settings.permission = mode }
                defaults[harness] = settings
            }
            return defaults
        }
        set {
            // Unchanged defaults are stored as absent so later releases can refine them.
            let standard = ChatDefaults()
            values["newChat.automaticTitles"] = newValue.automaticTitles ? nil : "off"
            values["newChat.agents"] = newValue.agents.encoded
            values["newChat.harness"] = newValue.harness == standard.harness ? nil : newValue.harness.rawValue
            for harness in Harness.allCases {
                let key = "newChat.\(harness.rawValue).", settings = newValue[harness], initial = standard[harness]
                values[key + "model"] = settings.model == initial.model ? nil : settings.model
                values[key + "effort"] = settings.effort == initial.effort ? nil : settings.effort
                values[key + "fastMode"] = settings.fastMode ? "on" : nil
                values[key + "permission"] = settings.permission == initial.permission ? nil : settings.permission
            }
            persist()
        }
    }

    // MARK: Theme

    /// The chrome theme for one color mode, with defaults for anything not customized.
    func chromeTheme(_ variant: ThemeVariant) -> ChromeTheme {
        ChromeTheme.stored(values["theme.\(variant.rawValue)"], variant: variant)
    }
    /// The preset the color mode's theme started from.
    func themePreset(_ variant: ThemeVariant) -> ThemePreset {
        values["themePreset.\(variant.rawValue)"].flatMap(ThemePreset.named) ?? .standard
    }
    /// The interface font family, or `nil` for the system font.
    var uiFont: String? {
        get { values["uiFont"].map { $0 == Self.systemFont ? nil : $0 } ?? DesktopFont.standardFamily }
        set { updateTheme([("uiFont", newValue == DesktopFont.standardFamily ? nil : newValue ?? Self.systemFont)]) }
    }
    /// Saves one color mode's theme. Defaults are stored as absent so later releases can refine them.
    func setChromeTheme(_ theme: ChromeTheme, preset: ThemePreset? = nil, for variant: ThemeVariant) {
        var changes: [(String, String?)] = [("theme.\(variant.rawValue)", theme == .standard(variant) ? nil : theme.encoded)]
        changes.append(("themeVersion.\(variant.rawValue)", theme == .standard(variant) ? nil : "3"))
        if variant == .dark { changes.append(("darkForegroundVersion", nil)) }
        if let preset { changes.append(("themePreset.\(variant.rawValue)", preset == .standard ? nil : preset.id)) }
        updateTheme(changes)
    }
    private(set) var themeSnapshot = ThemeRuntime.Snapshot.standard
    var hasAppearanceChanges: Bool {
        Self.themeKeys.contains { values[$0] != nil } || conversationTypeface != .interface || textSize != 15 || reduceMotion
    }
    /// Restores the theme, fonts, text size and motion. The color mode is a separate choice and stays.
    func resetAppearance() {
        updateTheme((Self.themeKeys + ["font", "textSize", "reduceMotion"]).map { key -> (String, String?) in (key, nil) })
    }

    private static let systemFont = "System"
    private static let themeKeys = ["theme.light", "theme.dark", "themePreset.light", "themePreset.dark", "darkForegroundVersion", "themeVersion.dark", "themeVersion.light", "uiFont"]

    private func updateTheme(_ changes: [(String, String?)]) {
        for (key, value) in changes { values[key] = value }
        persist()
        publishTheme()
    }

    private func publishTheme() {
        themeSnapshot = .init(light: ThemePalette(theme: chromeTheme(.light), variant: .light),
                              dark: ThemePalette(theme: chromeTheme(.dark), variant: .dark), uiFont: uiFont)
        ThemeRuntime.shared.apply(themeSnapshot)
    }

    /// Older builds serialized the full preset even when only its accent was edited.
    private func migrateStandardColors() {
        for variant in ThemeVariant.allCases {
            guard values["theme.\(variant.rawValue)"] != nil, values["themeVersion.\(variant.rawValue)"] == nil,
                  themePreset(variant) == .standard else { continue }
            var theme = chromeTheme(variant)
            let defaults = ChromeTheme.standard(variant)
            if theme.background == (variant == .dark ? "#000000" : "#ffffff") {
                theme.background = defaults.background
            }
            if variant == .dark, values["darkForegroundVersion"] == nil, theme.foreground == "#ededed" {
                theme.foreground = defaults.foreground
            }
            setChromeTheme(theme, for: variant)
        }
    }

    /// Earlier builds saved one accent name for both color modes; keep the named accents.
    private func migrateLegacyAccent() {
        guard let name = values.removeValue(forKey: "accent") else { return }
        if let accent = AccentChoice(rawValue: name.lowercased()), accent != .preset, accent != .mono {
            for variant in ThemeVariant.allCases where values["theme.\(variant.rawValue)"] == nil {
                var theme = ChromeTheme.standard(variant)
                theme.accent = accent.hex(variant, preset: .standard)
                theme.accentChoice = accent.rawValue
                values["theme.\(variant.rawValue)"] = theme.encoded
            }
        }
        persist()
    }

    var sidebarOptions: SidebarOptions {
        get {
            let stored = values["sidebarOptions"]
            if let decoded = decodedSidebarOptions, decoded.source == stored { return decoded.options }
            let options = stored.flatMap { try? JSONDecoder().decode(SidebarOptions.self, from: Data($0.utf8)) } ?? SidebarOptions()
            decodedSidebarOptions = (stored, options)
            return options
        }
        set {
            if let encoded = try? JSONEncoder().encode(newValue) { write("sidebarOptions", String(decoding: encoded, as: UTF8.self)) }
        }
    }

    func projectIcon(_ project: DesktopProject) -> String {
        ProjectIcon.canonicalID(values["glyph.\(project.id)"] ?? project.icon ?? "folder")
    }
    func clearLegacyGlyph(_ id: String) {
        if values["glyph.\(id)"] != nil { write("glyph.\(id)", nil) }
    }
    func isPinned(_ id: String) -> Bool { values["pinned.\(id)"] == "on" }
    func togglePin(_ id: String) { write("pinned.\(id)", isPinned(id) ? nil : "on") }
    func shortcut(_ action: DesktopAction) -> Shortcut {
        let stored = values["key.\(action.rawValue)"].flatMap {
            $0.components(separatedBy: "+").last?.count == 1 ? $0 : nil
        }
        return Shortcut(stored ?? action.defaultBinding)
    }
    func setShortcut(_ key: Shortcut, for action: DesktopAction) -> String? {
        let reserved = ["cmd+q", "cmd+w", "cmd+h", "cmd+m", "cmd+c", "cmd+v", "cmd+x", "cmd+a", "cmd+z", "cmd+shift+z"]
        if reserved.contains(key.value) { return "macOS uses that shortcut. Choose another." }
        let fixed = ["cmd+t": "New detail tab", "cmd+f": "Find in file", "cmd+shift+d": "Dictate"]
        if let title = fixed[key.value] { return "\(title) already uses that shortcut." }
        if let other = DesktopAction.allCases.first(where: { $0 != action && shortcut($0) == key }) {
            return "\(other.title) already uses that shortcut."
        }
        write("key.\(action.rawValue)", key.value)
        return nil
    }
    func resetShortcuts() {
        for action in DesktopAction.allCases { values.removeValue(forKey: "key.\(action.rawValue)") }
        write("key.\(DesktopAction.newChat.rawValue)", nil)
    }
}
