import AppKit
import SwiftUI

enum DesktopAction: String, CaseIterable, Identifiable {
    case newChat, openFolder, search, sidebar, composer, refresh, settings
    var id: Self { self }

    var title: String {
        switch self {
        case .newChat: "New chat"
        case .openFolder: "Open folder"
        case .search: "Search chats"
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
    var key: KeyEquivalent { KeyEquivalent(Character(parts.last ?? " ")) }
    var modifiers: EventModifiers {
        var flags: EventModifiers = []
        if parts.contains("cmd") { flags.insert(.command) }
        if parts.contains("ctrl") { flags.insert(.control) }
        if parts.contains("opt") { flags.insert(.option) }
        if parts.contains("shift") { flags.insert(.shift) }
        return flags
    }
    var label: String {
        parts.map { ["cmd": "⌘", "ctrl": "⌃", "opt": "⌥", "shift": "⇧"][$0] ?? $0.uppercased() }.joined()
    }
    init(_ value: String) { self.value = value }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard flags.contains(.command) || flags.contains(.control) || flags.contains(.option),
              let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1,
              let scalar = key.unicodeScalars.first, scalar.isASCII,
              scalar.value >= 33, scalar.value < 127, key != "+" else { return nil }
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
final class DesktopPreferences: ObservableObject {
    @Published private var values: [String: String]
    @Published private(set) var fileError: String?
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
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
            let obsolete = ["displayName", "avatar", "personalGreeting"]
            if obsolete.contains(where: { values[$0] != nil }) {
                for key in obsolete { values.removeValue(forKey: key) }
                persist()
            }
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
    var accentName: String {
        get { values["accent"] ?? "Coral" }
        set { write("accent", newValue) }
    }
    var accent: Color { PanelColor.tint(accentName) }
    var sendKey: String {
        get { values["sendKey"] ?? "Return" }
        set { write("sendKey", newValue) }
    }
    var conversationTypeface: ConversationTypeface {
        // Older builds also saved "System" when resetting appearance to its default.
        get { values["font"].flatMap(ConversationTypeface.init(rawValue:)) ?? .openSans }
        set { write("font", newValue.rawValue) }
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
    var expandedTools: Bool {
        get { values["expandedTools"] == "on" }
        set { write("expandedTools", newValue ? "on" : "off") }
    }
    var reduceMotion: Bool {
        get { values["reduceMotion"] == "on" }
        set { write("reduceMotion", newValue ? "on" : "off") }
    }

    var sidebarOptions: SidebarOptions {
        get {
            guard let stored = values["sidebarOptions"]?.data(using: .utf8),
                  let options = try? JSONDecoder().decode(SidebarOptions.self, from: stored) else { return SidebarOptions() }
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
