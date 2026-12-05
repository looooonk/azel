import AppKit
import Observation
import os
import SwiftUI

/// The palettes for both color modes and the interface font that are active right now.
///
/// `PanelColor` and `DesktopFont` are static, so the views using them can't observe preferences.
/// They read this snapshot instead: `DesktopPreferences` publishes each theme change here, and
/// `ThemeHost` then has SwiftUI resolve every themed color again.
final class ThemeRuntime: Observable, Sendable {
    struct Snapshot: Equatable, Sendable {
        var light: ThemePalette
        var dark: ThemePalette
        /// The interface font family, or `nil` for the system font.
        var uiFont: String?
    }

    static let shared = ThemeRuntime()

    private let fonts = ObservationRegistrar()
    private let state = OSAllocatedUnfairLock(initialState: Snapshot(
        light: .standard(.light), dark: .standard(.dark), uiFont: DesktopFont.standardFamily))

    var snapshot: Snapshot { state.withLock { $0 } }
    var uiFont: String? {
        fonts.access(self, keyPath: \.uiFont)
        return state.withLock { $0.uiFont }
    }

    func palette(_ variant: ThemeVariant) -> ThemePalette {
        state.withLock { variant == .dark ? $0.dark : $0.light }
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

    /// A color that follows the active theme in whichever appearance draws it.
    static func color(_ role: ThemeRole) -> Color { Color(nsColor: nsColor(role)) }

    static func nsColor(_ role: ThemeRole) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return shared.palette(dark ? .dark : .light)[role].nsColor
        }
    }
}

extension View {
    /// Applies the color mode, theme foreground and accent to the workspace window.
    func themeHost(_ prefs: DesktopPreferences) -> some View { modifier(ThemeHost(prefs: prefs)) }
}

private struct ThemeVariantKey: EnvironmentKey {
    static let defaultValue: ThemeVariant? = nil
}

extension EnvironmentValues {
    /// The color mode the window shows. Unlike `colorScheme`, it holds steady while `ThemeHost`
    /// briefly inverts the scheme to redraw a theme change; `nil` outside a theme host.
    var themeVariant: ThemeVariant? {
        get { self[ThemeVariantKey.self] }
        set { self[ThemeVariantKey.self] = newValue }
    }
}

private struct ThemeHost: ViewModifier {
    @ObservedObject var prefs: DesktopPreferences
    @StateObject private var redraw = ThemeRedraw()
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .foregroundStyle(PanelColor.ink)
            .tint(PanelColor.accent)
            .environment(\.colorScheme, redraw.inverted ? (scheme == .dark ? .light : .dark) : scheme)
            .environment(\.themeVariant, ThemeVariant(scheme))
            .background(WindowReader { redraw.attach($0) })
            // AppKit's app appearance reliably returns to the system setting, unlike a nil preferredColorScheme.
            .onChange(of: prefs.appearance, initial: true) { _, mode in
                NSApp.appearance = switch mode {
                case "Light": NSAppearance(named: .aqua)
                case "Dark": NSAppearance(named: .darkAqua)
                default: nil
                }
            }
            .onChange(of: prefs.themeSignature) { redraw.schedule() }
    }
}

/// Makes SwiftUI resolve dynamic colors again after the palette changes.
///
/// SwiftUI caches a resolved `NSColor` until the color scheme changes, so a theme edit within
/// one scheme renders the window once with the opposite scheme before restoring it. Both
/// passes happen in one run-loop turn, so only the final frame reaches the screen.
@MainActor
private final class ThemeRedraw: ObservableObject {
    @Published private(set) var inverted = false
    private weak var window: NSWindow?
    private var scheduled = false

    func attach(_ window: NSWindow?) {
        guard let window, window !== self.window else { return }
        self.window = window
        window.backgroundColor = ThemeRuntime.nsColor(.canvas)
    }

    func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.perform() }
    }

    private func perform() {
        scheduled = false
        guard let window, let host = window.contentView else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { inverted = true }
        host.layoutSubtreeIfNeeded()
        withTransaction(transaction) { inverted = false }
        window.backgroundColor = ThemeRuntime.nsColor(.canvas)
    }
}

private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    final class Probe: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            found?(window)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.found = found
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) { probe.found = found }
}
