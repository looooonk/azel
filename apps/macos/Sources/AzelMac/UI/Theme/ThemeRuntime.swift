import AppKit
import Observation
import os
import SwiftUI

/// The interface font and fallback palettes for views outside a themed window.
final class ThemeRuntime: Observable, Sendable {
    struct Snapshot: Equatable, Sendable {
        static let standard = Self(light: .standard(.light), dark: .standard(.dark), uiFont: DesktopFont.standardFamily)
        var light: ThemePalette
        var dark: ThemePalette
        /// The interface font family, or `nil` for the system font.
        var uiFont: String?

        func palette(_ variant: ThemeVariant) -> ThemePalette { variant == .dark ? dark : light }
    }

    static let shared = ThemeRuntime()

    private let fonts = ObservationRegistrar()
    private let state = OSAllocatedUnfairLock(initialState: Snapshot.standard)

    var snapshot: Snapshot { state.withLock { $0 } }
    var uiFont: String? {
        fonts.access(self, keyPath: \.uiFont)
        return state.withLock { $0.uiFont }
    }

    func palette(_ variant: ThemeVariant) -> ThemePalette {
        state.withLock { $0.palette(variant) }
    }

    func apply(_ snapshot: Snapshot) {
        // Font choices are read inside individual control bodies. Updating only the outer
        // workspace leaves controls with an explicit font drawing the previous family.
        if state.withLock({ $0.uiFont != snapshot.uiFont }) {
            fonts.withMutation(of: self, keyPath: \.uiFont) { state.withLock { $0 = snapshot } }
        } else {
            state.withLock { $0 = snapshot }
        }
    }

    /// Keep static color tokens while letting SwiftUI track palette changes at their drawing sites.
    static func color(_ role: ThemeRole) -> Color { Color(PaletteStyle(role: role)) }
}

private struct PaletteStyle: Hashable, ShapeStyle {
    let role: ThemeRole

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let color = environment.themePalette[role]
        return Color(.sRGB, red: color.rgb.red / 255, green: color.rgb.green / 255,
                     blue: color.rgb.blue / 255, opacity: color.alpha).resolve(in: environment)
    }
}

extension View {
    func themeHost(_ prefs: DesktopPreferences) -> some View { modifier(ThemeHost(prefs: prefs)) }
}

private struct ThemeSnapshotKey: EnvironmentKey {
    static let defaultValue: ThemeRuntime.Snapshot? = nil
}

extension EnvironmentValues {
    var themeSnapshot: ThemeRuntime.Snapshot? {
        get { self[ThemeSnapshotKey.self] }
        set { self[ThemeSnapshotKey.self] = newValue }
    }

    var themePalette: ThemePalette {
        (themeSnapshot ?? ThemeRuntime.shared.snapshot).palette(ThemeVariant(colorScheme))
    }

    var themeVariant: ThemeVariant? { themeSnapshot == nil ? nil : ThemeVariant(colorScheme) }
}

private struct ThemeHost: ViewModifier {
    @ObservedObject var prefs: DesktopPreferences
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let snapshot = prefs.themeSnapshot
        content
            .foregroundStyle(PanelColor.ink)
            .tint(PanelColor.accent)
            .environment(\.themeSnapshot, snapshot)
            .background(WindowBackground(color: snapshot.palette(ThemeVariant(scheme)).canvas.nsColor))
            .onChange(of: prefs.appearance, initial: true) { _, mode in
                NSApp.appearance = switch mode {
                case "Light": NSAppearance(named: .aqua)
                case "Dark": NSAppearance(named: .darkAqua)
                default: nil
                }
            }
    }
}

private struct WindowBackground: NSViewRepresentable {
    let color: NSColor

    final class Probe: NSView {
        var color: NSColor? {
            didSet { if color != oldValue { applyColor() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyColor()
        }

        private func applyColor() {
            if let color { window?.backgroundColor = color }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context: Context) { probe.color = color }
}
