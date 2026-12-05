import Foundation

extension DesktopPreferences {
    /// Starts a color mode's theme from a preset, keeping the user's contrast.
    func applyPreset(_ preset: ThemePreset, to variant: ThemeVariant) {
        var theme = preset.theme(variant)
        theme.contrast = chromeTheme(variant).contrast
        setChromeTheme(theme, preset: preset, for: variant)
        if let font = preset.font { uiFont = font }
    }

    /// The color mode's theme as text that `importTheme(_:into:)` reads back.
    func exportTheme(_ variant: ThemeVariant) -> String {
        ThemeShare.encode(ThemeShare.Shared(variant: variant, preset: themePreset(variant),
                                            theme: chromeTheme(variant), font: .some(uiFont)))
    }

    /// Replaces the color mode's theme with one copied from Azel.
    /// - Throws: `ThemeShare.Failure` when the text isn't a theme for this color mode.
    func importTheme(_ text: String, into variant: ThemeVariant) throws {
        let shared = try ThemeShare.decode(text)
        guard shared.variant == variant else { throw ThemeShare.Failure.otherVariant(shared.variant) }
        setChromeTheme(shared.theme, preset: shared.preset, for: variant)
        switch shared.font {
        case .none: break
        case .some(nil): uiFont = nil
        // A font this Mac lacks keeps the current one rather than silently switching to the system font.
        case .some(let name?): if let family = DesktopFont.installedFamily(name) { uiFont = family }
        }
    }
}

/// Azel's copyable theme text: `azel-theme-v1:` followed by base64url-encoded JSON.
enum ThemeShare {
    static let prefix = "azel-theme-v1:"

    /// A theme as copied, for one color mode.
    struct Shared: Equatable {
        let variant: ThemeVariant
        let preset: ThemePreset
        let theme: ChromeTheme
        /// `.none` leaves the interface font alone; `.some(nil)` selects the system font.
        let font: String??
    }

    enum Failure: LocalizedError, Equatable {
        case unreadable
        case otherVariant(ThemeVariant)

        var errorDescription: String? {
            switch self {
            case .unreadable: "That isn’t a theme copied from Azel."
            case .otherVariant(let variant):
                "This is a \(variant.rawValue) theme. Switch the color mode to \(variant.title) to import it."
            }
        }
    }

    static func encode(_ shared: Shared) -> String {
        let payload = Payload(version: 1, mode: shared.variant.rawValue, preset: shared.preset.id,
                              accent: shared.theme.accent, accentChoice: shared.theme.accentChoice,
                              background: shared.theme.background, foreground: shared.theme.foreground,
                              contrast: shared.theme.contrast,
                              font: shared.font.map { $0 ?? Payload.systemFont })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Encoding plain strings and integers can't fail.
        let data = (try? encoder.encode(payload)) ?? Data()
        return prefix + data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// - Throws: `Failure.unreadable` unless the text is a current Azel theme with valid colors.
    static func decode(_ text: String) throws -> Shared {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { throw Failure.unreadable }
        var body = trimmed.dropFirst(prefix.count)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        guard let data = Data(base64Encoded: body),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.version == 1,
              let variant = ThemeVariant(rawValue: payload.mode),
              [payload.accent, payload.background, payload.foreground].allSatisfy({ RGB(hex: $0) != nil })
        else { throw Failure.unreadable }
        let preset = ThemePreset.named(payload.preset ?? "") ?? .standard
        let theme = ChromeTheme.Partial(accent: payload.accent, accentChoice: payload.accentChoice,
                                        background: payload.background, foreground: payload.foreground,
                                        contrast: payload.contrast).completed(with: preset.theme(variant))
        let font: String?? = payload.font.map { $0 == Payload.systemFont ? nil : $0 }
        return Shared(variant: variant, preset: preset, theme: theme, font: font)
    }

    private struct Payload: Codable {
        /// Written in place of a family name for the system font.
        static let systemFont = ""

        var version: Int
        var mode: String
        var preset: String?
        var accent: String
        var accentChoice: String?
        var background: String
        var foreground: String
        var contrast: Int?
        var font: String?
    }
}
