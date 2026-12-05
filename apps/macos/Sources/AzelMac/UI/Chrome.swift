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
        @State private var hover = false
        func shape() -> RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
        var body: some View {
            label.contentShape(shape())
                .background(active || hover || pressed ? PanelColor.hover : .clear, in: shape())
                .opacity(pressed ? 0.72 : 1)
                .onHover { hover = $0 }
        }
    }
}

struct SymbolButton: View {
    let title: String
    let symbol: String
    var active = false
    var side: CGFloat = 28
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .regular))
                .frame(width: side, height: side)
        }
        .buttonStyle(HoverButtonStyle(active: active, radius: side / 3))
        .accessibilityLabel(title).help(title)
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
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 10)
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
        }
        .buttonStyle(HoverButtonStyle())
    }
}

struct Avatar: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    var size: CGFloat = 25
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [prefs.accent.opacity(0.42), prefs.accent.opacity(0.92)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            if prefs.avatar == "initials", !prefs.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                let parts = prefs.profileTitle.split(whereSeparator: \.isWhitespace)
                Text(parts.prefix(2).compactMap(\.first).map(String.init).joined().uppercased())
                    .font(.system(size: size * 0.37, weight: .semibold))
            } else {
                Image(systemName: prefs.avatar == "initials" ? "person.fill" : prefs.avatar)
                    .font(.system(size: size * 0.45, weight: .medium))
            }
        }
        .foregroundStyle(.white).frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ProjectGlyph: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    let project: DesktopProject
    var body: some View {
        Image(systemName: prefs.glyph(project.id))
            .foregroundStyle(PanelColor.tint(project.color))
            .frame(width: 16)
    }
}

@MainActor
func chooseDirectory(initial: String? = nil) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Choose folder"
    if let initial { panel.directoryURL = URL(fileURLWithPath: initial, isDirectory: true) }
    return panel.runModal() == .OK ? panel.url : nil
}

func shortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
