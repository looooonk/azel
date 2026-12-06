import Foundation

/// A named starting point for a theme: an accent, background and foreground per color mode.
struct ThemePreset: Identifiable, Equatable, Sendable {
    struct Colors: Equatable, Sendable {
        let accent: String
        let foreground: String
        let background: String
    }

    let id: String
    let title: String
    /// `nil` when the preset has no palette for that color mode.
    let light: Colors?
    let dark: Colors?
    /// The interface font the preset switches to, if any.
    var font: String?

    func colors(_ variant: ThemeVariant) -> Colors? { variant == .dark ? dark : light }

    /// The preset as a complete theme. A color mode it lacks falls back to the ChatGPT palette.
    func theme(_ variant: ThemeVariant) -> ChromeTheme {
        let palette = self.colors(variant) ?? Self.chatGPT.colors(variant)!
        return ChromeTheme(accent: palette.accent,
                           accentChoice: self == .chatGPT ? AccentChoice.preset.rawValue : ChromeTheme.custom,
                           background: palette.background, foreground: palette.foreground,
                           contrast: ChromeTheme.standardContrast)
    }

    static func named(_ id: String) -> ThemePreset? { all.first { $0.id == id } }

    /// The presets listed under “Codex themes” for a color mode, alphabetically.
    static func codexThemes(_ variant: ThemeVariant) -> [ThemePreset] {
        all.filter { $0 != chatGPT && $0.colors(variant) != nil }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static let chatGPT = ThemePreset(id: "chatgpt", title: "ChatGPT",
                                     light: c("#339cff", "#1a1c1f", "#ffffff"), dark: c("#339cff", "#ffffff", "#181818"))
    static let vercel = ThemePreset(id: "vercel", title: "Vercel",
                                    light: c("#006aff", "#171717", "#f4f4f4"), dark: c("#006efe", "#dcdcdc", "#181818"),
                                    font: DesktopFont.standardFamily)
    static let standard = vercel

    static let all: [ThemePreset] = [
        chatGPT,
        p("absolutely", "Absolutely", light: c("#cc7d5e", "#2d2d2b", "#f9f9f7"), dark: c("#cc7d5e", "#f9f9f7", "#2d2d2b")),
        p("ayu", "Ayu", dark: c("#e6b450", "#bfbdb6", "#10141c")),
        p("catppuccin", "Catppuccin", light: c("#8839ef", "#4c4f69", "#eff1f5"), dark: c("#cba6f7", "#cdd6f4", "#1e1e2e")),
        p("dracula", "Dracula", dark: c("#ff79c6", "#f8f8f2", "#282a36")),
        p("everforest", "Everforest", light: c("#93b259", "#5c6a72", "#fdf6e3"), dark: c("#a7c080", "#d3c6aa", "#2d353b")),
        p("github", "GitHub", light: c("#0969da", "#1f2328", "#ffffff"), dark: c("#1f6feb", "#e6edf3", "#0d1117")),
        p("gruvbox", "Gruvbox", light: c("#458588", "#3c3836", "#fbf1c7"), dark: c("#458588", "#ebdbb2", "#282828")),
        p("linear", "Linear", light: c("#5e6ad2", "#1b1b1b", "#fcfcfd"), dark: c("#606acc", "#e3e4e6", "#0f0f11")),
        p("lobster", "Lobster", dark: c("#ff5c5c", "#e4e4e7", "#111827")),
        p("material", "Material", dark: c("#80cbc4", "#eeffff", "#212121")),
        p("matrix", "Matrix", dark: c("#1eff5a", "#b8ffca", "#040805")),
        p("monokai", "Monokai", dark: c("#99947c", "#f8f8f2", "#272822")),
        p("night-owl", "Night Owl", dark: c("#44596b", "#d6deeb", "#011627")),
        p("nord", "Nord", dark: c("#88c0d0", "#d8dee9", "#2e3440")),
        p("notion", "Notion", light: c("#3183d8", "#37352f", "#ffffff"), dark: c("#3183d8", "#d9d9d8", "#191919")),
        p("og", "OG", dark: c("#10a37f", "#d1d5db", "#343541")),
        p("one", "One", light: c("#526fff", "#383a42", "#fafafa"), dark: c("#4d78cc", "#abb2bf", "#282c34")),
        p("oscurange", "Oscurange", dark: c("#f9b98c", "#e6e6e6", "#0b0b0f")),
        p("proof", "Proof", light: c("#3d755d", "#2f312d", "#f5f3ed")),
        p("raycast", "Raycast", light: c("#ff6363", "#030303", "#ffffff"), dark: c("#ff6363", "#fefefe", "#101010")),
        p("rose-pine", "Rose Pine", light: c("#d7827e", "#575279", "#faf4ed"), dark: c("#ea9a97", "#e0def4", "#232136")),
        p("sentry", "Sentry", dark: c("#7055f6", "#e6dff9", "#2d2935")),
        p("solarized", "Solarized", light: c("#b58900", "#657b83", "#fdf6e3"), dark: c("#d30102", "#839496", "#002b36")),
        p("temple", "Temple", dark: c("#e4f222", "#c7e6da", "#02120c")),
        p("tokyo-night", "Tokyo Night", dark: c("#3d59a1", "#a9b1d6", "#1a1b26")),
        vercel,
        p("vscode-plus", "VS Code Plus", light: c("#007acc", "#000000", "#ffffff"), dark: c("#007acc", "#d4d4d4", "#1e1e1e")),
        p("xcode", "Xcode", light: c("#0e0eff", "#000000", "#ffffff"), dark: c("#5482ff", "#ffffff", "#1f1f24")),
    ]

    private static func p(_ id: String, _ title: String, light: Colors? = nil, dark: Colors? = nil) -> ThemePreset {
        ThemePreset(id: id, title: title, light: light, dark: dark)
    }

    private static func c(_ accent: String, _ foreground: String, _ background: String) -> Colors {
        Colors(accent: accent, foreground: foreground, background: background)
    }
}
