import AppKit
import SwiftUI

enum PanelColor {
    static func adaptive(_ light: Double, _ dark: Double) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(white: isDark ? dark : light, alpha: 1)
        })
    }

    static let canvas = adaptive(1, 0.006)
    static let sidebar = adaptive(0.978, 0.025)
    static let strip = adaptive(0.946, 0.062)
    static let panel = adaptive(0.970, 0.092)
    static let raised = adaptive(0.981, 0.122)
    static let line = adaptive(0.865, 0.153)
    static let hover = Color.primary.opacity(0.075)
    static let coral = Color(red: 0.97, green: 0.37, blue: 0.35)
    static let choices = ["Coral", "Blue", "Purple", "Green", "Orange"]
    static func tint(_ name: String) -> Color {
        switch name.lowercased() {
        case "blue": .blue
        case "cyan": .cyan
        case "teal": .teal
        case "purple", "violet", "lavender": .purple
        case "green", "lime": .green
        case "mint": .mint
        case "orange", "amber": .orange
        case "yellow": .yellow
        case "gray", "grey": .gray
        case "pink", "magenta": .pink
        case "red", "coral": coral
        default: .indigo
        }
    }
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
    var subtitle: String?
    var selected = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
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

struct ProjectGlyph: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    let project: DesktopProject
    var body: some View {
        ProjectIconMark(icon: prefs.projectIcon(project))
            .foregroundStyle(ProjectPalette.color(project.color))
            .frame(width: 16)
    }
}

func shortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
