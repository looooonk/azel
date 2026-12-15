import AppKit
import SwiftUI

/// Workspace colors derived from the active Appearance theme in both color modes.
/// Each one follows Settings › Appearance edits and light, dark or system switches.
enum PanelColor {
    static func adaptive(_ light: Double, _ dark: Double) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(white: isDark ? dark : light, alpha: 1)
        })
    }

    /// The theme background behind app content.
    static let canvas = ThemeRuntime.color(.canvas)
    static let titleBar = ThemeRuntime.color(.titleBar)
    static let sidebar = ThemeRuntime.color(.sidebar)
    static let strip = ThemeRuntime.color(.strip)
    static let panel = ThemeRuntime.color(.panel)
    /// Floating surfaces: the composer, menus and hints.
    static let raised = ThemeRuntime.color(.raised)
    static let line = ThemeRuntime.color(.line)
    static let hover = ThemeRuntime.color(.hover)
    /// The muted fill behind the user's own messages.
    static let bubble = ThemeRuntime.color(.bubble)
    /// The theme foreground for primary and body text.
    static let ink = ThemeRuntime.color(.ink)
    static let secondaryInk = ThemeRuntime.color(.secondaryInk)
    static let tertiaryInk = ThemeRuntime.color(.tertiaryInk)
    static let accent = ThemeRuntime.color(.accent)
    /// Black or white, whichever stays legible on `accent`.
    static let onAccent = ThemeRuntime.color(.onAccent)
}

struct HoverButtonStyle: ButtonStyle {
    var active = false
    var radius: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(label: configuration.label, active: active, pressed: configuration.isPressed, radius: radius)
    }

    private struct HoverLabel: View {
        let label: ButtonStyleConfiguration.Label
        let active: Bool
        let pressed: Bool
        let radius: CGFloat
        @Environment(\.desktopMotion) private var motion
        @State private var hover = false
        func shape() -> RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
        var body: some View {
            label.contentShape(shape())
                .background(active || hover || pressed ? PanelColor.hover : .clear, in: shape())
                .opacity(pressed ? 0.72 : 1)
                .animation(motion, value: hover || active)
                .animation(motion, value: pressed)
                .onHover { hover = $0 }
        }
    }
}

struct SymbolButton: View {
    let title: String
    let symbol: String
    var active = false
    var side: CGFloat = 28
    var glyphVisible = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .regular))
                .opacity(glyphVisible ? 1 : 0)
                .frame(width: side, height: side)
        }
        .buttonStyle(HoverButtonStyle(active: active, radius: side / 3))
        .accessibilityLabel(HelpText.split(title).label).azelHelp(title)
    }
}

struct SelectRow: View {
    let title: String
    var symbol: String?
    var harness: Harness?
    var subtitle: String?
    var selected = false
    var action: () -> Void
    var body: some View {
        PopupMenuButton(selected: selected, action: action) {
            HStack(spacing: 8) {
                if let harness { BrandMark.harness(harness).frame(width: 16) }
                if let symbol { Image(systemName: symbol).frame(width: 16) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).lineLimit(1)
                    if let subtitle { Text(subtitle).font(DesktopFont.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 10)
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
        }
        .buttonStyle(HoverButtonStyle())
    }
}

/// Sweep the same glint as “Working” over just the title, leaving the
/// harness mark, activity spinner and hover buttons outside its bounds.
struct SessionTitle: View {
    @Environment(\.desktopMotion) private var motion
    @Environment(\.themePalette) private var palette
    let session: DesktopSession

    var body: some View {
        let white = session.active && palette.canvas.rgb.contrastRatio(with: .white) >= ThemePalette.minimumTextContrast
        let title = Text(session.title).lineLimit(1).foregroundStyle(white ? Color.white : PanelColor.ink)
        title.overlay {
            if session.active && motion != nil {
                // White on white needs a soft edge to catch the light. Only
                // the moving mask gets a glow, so the text stays full strength.
                GlintLayers(label: title.shadow(color: .white, radius: 1.5), color: white ? .white : PanelColor.ink.opacity(0.7))
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }
}

struct ProjectGlyph: View {
    @Environment(DesktopPreferences.self) private var prefs
    let project: DesktopProject
    var body: some View {
        ProjectIconMark(icon: prefs.projectIcon(project), size: 13)
            .foregroundStyle(ProjectPalette.color(project.color))
            .frame(width: 16)
    }
}

func shortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
