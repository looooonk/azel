import AppKit

/// A themed color with opacity, ready for AppKit.
struct ThemeColor: Equatable, Sendable {
    let rgb: RGB
    var alpha = 1.0

    var nsColor: NSColor { rgb.nsColor.withAlphaComponent(alpha) }
}

/// The surfaces, lines and text colors Azel derives from one `ChromeTheme`.
///
/// Every role is the background moved toward the foreground by a fixed share, scaled by the
/// contrast setting. The shares are measured from the reference recording, so the default dark
/// theme draws a charcoal canvas with subtly raised surfaces and softer foreground text.
struct ThemePalette: Equatable, Sendable {
    let variant: ThemeVariant
    let canvas: ThemeColor
    let titleBar: ThemeColor
    let sidebar: ThemeColor
    let panel: ThemeColor
    let strip: ThemeColor
    let raised: ThemeColor
    let line: ThemeColor
    let hover: ThemeColor
    let bubble: ThemeColor
    let ink: ThemeColor
    let secondaryInk: ThemeColor
    let tertiaryInk: ThemeColor
    let accent: ThemeColor
    let onAccent: ThemeColor

    static func standard(_ variant: ThemeVariant) -> ThemePalette {
        ThemePalette(theme: .standard(variant), variant: variant)
    }

    init(theme: ChromeTheme, variant: ThemeVariant) {
        let fallback = ChromeTheme.standard(variant)
        let background = RGB(hex: theme.background) ?? RGB(hex: fallback.background)!
        let foreground = RGB(hex: theme.foreground) ?? RGB(hex: fallback.foreground)!
        let accent = RGB(hex: theme.accent) ?? RGB(hex: fallback.accent)!
        let strength = Self.strength(theme.contrast)
        let shares = variant == .dark ? Shares.dark : Shares.light
        func surface(_ share: Double) -> ThemeColor {
            ThemeColor(rgb: background.blended(toward: foreground, share * strength))
        }
        func wash(_ share: Double) -> ThemeColor {
            ThemeColor(rgb: foreground, alpha: min(1, share * strength))
        }

        self.variant = variant
        canvas = ThemeColor(rgb: background)
        titleBar = surface(0.01)
        // A dark sidebar sinks below the canvas; a light one takes a faint tint of the text color.
        sidebar = variant == .dark
            ? ThemeColor(rgb: background.blended(toward: .black, shares.sidebar * strength))
            : surface(shares.sidebar)
        panel = surface(shares.panel)
        strip = surface(shares.strip)
        raised = surface(shares.raised)
        line = wash(shares.line)
        hover = wash(shares.hover)
        bubble = wash(shares.bubble)
        let text = Self.bodyText(foreground, on: background, strength: strength)
        ink = ThemeColor(rgb: text)
        secondaryInk = ThemeColor(rgb: text, alpha: min(1, 0.55 + 0.14 * strength))
        tertiaryInk = ThemeColor(rgb: text, alpha: min(1, 0.34 + 0.14 * strength))
        self.accent = ThemeColor(rgb: accent)
        onAccent = ThemeColor(rgb: Self.label(on: accent))
    }

    /// Scales every derived share: 0.5 at the lowest contrast, 1 by default and 1.5 at the highest.
    static func strength(_ contrast: Int) -> Double {
        let clamped = min(ChromeTheme.contrastRange.upperBound, max(ChromeTheme.contrastRange.lowerBound, contrast))
        return 0.5 + Double(clamped) / 100
    }

    /// The minimum contrast ratio body text keeps against the canvas, whatever colors are chosen.
    static let minimumTextContrast = 3.0

    /// Primary text: exactly the theme foreground at the default contrast, eased toward the
    /// background below it and toward black or white above it. A foreground too close to the
    /// background moves toward the farther of black and white until it reaches the minimum.
    static func bodyText(_ foreground: RGB, on background: RGB, strength: Double) -> RGB {
        let pole: RGB = background.contrastRatio(with: .white) >= background.contrastRatio(with: .black) ? .white : .black
        let text = strength < 1
            ? background.blended(toward: foreground, 0.85 + 0.15 * strength)
            : foreground.blended(toward: pole, (strength - 1) * 0.5)
        guard text.contrastRatio(with: background) < minimumTextContrast else { return text }
        return stride(from: 0.1, through: 1, by: 0.1).lazy
            .map { foreground.blended(toward: pole, $0) }
            .first { $0.contrastRatio(with: background) >= minimumTextContrast } ?? pole
    }

    /// White labels on accent fills, as macOS draws them, unless white would fall below 2.5:1.
    static func label(on fill: RGB) -> RGB {
        fill.contrastRatio(with: .white) >= 2.5 ? .white : .black
    }

    /// How far each role sits from the background at the default contrast.
    private struct Shares {
        let sidebar, panel, strip, raised, line, hover, bubble: Double

        static let dark = Shares(sidebar: 0.12, panel: 0.059, strip: 0.072, raised: 0.093,
                                 line: 0.082, hover: 0.08, bubble: 0.038)
        static let light = Shares(sidebar: 0.035, panel: 0.027, strip: 0.045, raised: 0.012,
                                  line: 0.1, hover: 0.064, bubble: 0.047)
    }
}

/// Theme colors that static, appearance-independent call sites resolve at draw time.
enum ThemeRole: Hashable, Sendable {
    case canvas, titleBar, sidebar, panel, strip, raised, line, hover, bubble
    case ink, secondaryInk, tertiaryInk, accent, onAccent
}

extension ThemePalette {
    subscript(role: ThemeRole) -> ThemeColor {
        switch role {
        case .canvas: canvas
        case .titleBar: titleBar
        case .sidebar: sidebar
        case .panel: panel
        case .strip: strip
        case .raised: raised
        case .line: line
        case .hover: hover
        case .bubble: bubble
        case .ink: ink
        case .secondaryInk: secondaryInk
        case .tertiaryInk: tertiaryInk
        case .accent: accent
        case .onAccent: onAccent
        }
    }
}
