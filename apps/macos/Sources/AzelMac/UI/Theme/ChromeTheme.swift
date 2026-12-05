import AppKit
import SwiftUI

/// The light or dark half of an appearance. Each color mode keeps its own theme.
enum ThemeVariant: String, Codable, CaseIterable, Sendable {
    case light, dark

    init(_ scheme: ColorScheme) { self = scheme == .dark ? .dark : .light }

    var title: String { self == .dark ? "Dark" : "Light" }
}

/// An opaque sRGB color with 8-bit channels, the precision of a hex color.
struct RGB: Equatable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    static let black = RGB(red: 0, green: 0, blue: 0)
    static let white = RGB(red: 255, green: 255, blue: 255)

    init(red: Double, green: Double, blue: Double) {
        self.red = red; self.green = green; self.blue = blue
    }

    /// Parses `#rrggbb`, ignoring case and surrounding whitespace.
    /// - Returns: `nil` unless the text is a `#` followed by exactly six hex digits.
    init?(hex: String) {
        let text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count == 7, text.first == "#", text.dropFirst().allSatisfy(\.isHexDigit),
              let value = UInt32(text.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 255), green: Double(value >> 8 & 255), blue: Double(value & 255))
    }

    init(_ color: NSColor) {
        let srgb = color.usingColorSpace(.sRGB) ?? .black
        func channel(_ value: CGFloat) -> Double { (min(1, max(0, Double(value))) * 255).rounded() }
        self.init(red: channel(srgb.redComponent), green: channel(srgb.greenComponent), blue: channel(srgb.blueComponent))
    }

    /// Lowercase `#rrggbb`, the form stored in preferences.
    var hex: String {
        String(format: "#%02x%02x%02x", Int(red.rounded()), Int(green.rounded()), Int(blue.rounded()))
    }

    /// The color `fraction` of the way to `other`, rounded to whole channel values.
    func blended(toward other: RGB, _ fraction: Double) -> RGB {
        let t = min(1, max(0, fraction))
        func blend(_ a: Double, _ b: Double) -> Double { (a + (b - a) * t).rounded() }
        return RGB(red: blend(red, other.red), green: blend(green, other.green), blue: blend(blue, other.blue))
    }

    /// WCAG relative luminance, from 0 for black to 1 for white.
    var luminance: Double {
        func linear(_ value: Double) -> Double {
            let c = value / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio between two colors, from 1 to 21.
    func contrastRatio(with other: RGB) -> Double {
        let (lighter, darker) = luminance > other.luminance ? (luminance, other.luminance) : (other.luminance, luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    var nsColor: NSColor { NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1) }
    var color: Color { Color(nsColor: nsColor) }
}

/// One color mode's theme: the preset colors it started from plus the user's adjustments.
///
/// Colors are lowercase `#rrggbb`. `accentChoice` is an `AccentChoice` name, or `custom`
/// when the accent was picked by hand.
struct ChromeTheme: Codable, Equatable, Sendable {
    var accent: String
    var accentChoice: String
    var background: String
    var foreground: String
    /// 0…100; 50 keeps the derived surfaces as designed.
    var contrast: Int

    static let custom = "custom"
    static let standardContrast = 50
    static let contrastRange = 0...100

    /// Azel's default: the Vercel preset in the reference recording.
    static func standard(_ variant: ThemeVariant) -> ChromeTheme {
        ThemePreset.standard.theme(variant)
    }

    var accentPreset: AccentChoice? { AccentChoice(rawValue: accentChoice) }

    /// Reads a stored theme, replacing missing or malformed fields with the variant's defaults.
    static func stored(_ json: String?, variant: ThemeVariant) -> ChromeTheme {
        let fallback = standard(variant)
        guard let data = json?.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Partial.self, from: data) else { return fallback }
        return stored.completed(with: fallback)
    }

    var encoded: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// Every field optional, for reading stored or pasted themes leniently.
    struct Partial: Codable, Equatable {
        var accent: String?
        var accentChoice: String?
        var background: String?
        var foreground: String?
        var contrast: Int?

        func completed(with fallback: ChromeTheme) -> ChromeTheme {
            func hex(_ value: String?, _ fallback: String) -> String { value.flatMap(RGB.init(hex:))?.hex ?? fallback }
            let choice = accentChoice.flatMap { AccentChoice(rawValue: $0)?.rawValue ?? ($0 == ChromeTheme.custom ? $0 : nil) }
            return ChromeTheme(accent: hex(accent, fallback.accent), accentChoice: choice ?? fallback.accentChoice,
                               background: hex(background, fallback.background),
                               foreground: hex(foreground, fallback.foreground),
                               contrast: contrast.map { min(100, max(0, $0)) } ?? fallback.contrast)
        }
    }
}

/// Named accents offered next to a hand-picked color.
enum AccentChoice: String, CaseIterable, Sendable {
    case preset, blue, green, yellow, pink, orange, purple, mono

    /// The monochrome accent follows the foreground: white in dark mode and black in light mode.
    func title(_ variant: ThemeVariant) -> String {
        switch self {
        case .preset: "Default"
        case .mono: variant == .dark ? "White" : "Black"
        default: rawValue.capitalized
        }
    }

    /// The accent this choice selects. `Default` is the theme preset's own accent.
    func hex(_ variant: ThemeVariant, preset: ThemePreset) -> String {
        switch self {
        case .preset: preset.theme(variant).accent
        case .blue: "#3a83f7"
        case .green: "#53b559"
        case .yellow: "#f6c543"
        case .pink: "#f077af"
        case .orange: "#ee7c37"
        case .purple: "#a67df2"
        case .mono: variant == .dark ? "#ffffff" : "#000000"
        }
    }
}
