import SwiftUI

/// Settings › Appearance: color mode, a theme preset whose accent, background and foreground
/// can be adjusted, the interface font, and advanced options.
///
/// Theme edits apply to the color mode on screen, so System edits whichever mode macOS shows.
struct AppearanceSettings: View {
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeVariant) private var shownVariant
    @Environment(\.desktopMotion) private var motion
    @State private var advanced = false

    // Not `scheme` alone: it inverts for a moment while a theme change redraws the window.
    private var variant: ThemeVariant { shownVariant ?? ThemeVariant(scheme) }

    var body: some View {
        let theme = prefs.chromeTheme(variant)
        VStack(alignment: .leading, spacing: 0) {
            rows(theme)
        }
    }

    @ViewBuilder private func rows(_ theme: ChromeTheme) -> some View {
        SettingsHeading("Visual style")
        AppearanceRow("Color mode", "Use light or dark colors, or follow your system setting") { ColorModePicker() }
        AppearanceRow("Theme", "Start with a preset, then adjust its colors and fonts") {
            HStack(spacing: 4) {
                ThemeImportButton(variant: variant)
                ThemeCopyButton(variant: variant)
                ThemePresetMenu(variant: variant).padding(.leading, 4)
            }
        }
        AppearanceRow("Accent", "Set the color for highlights and selected controls") {
            HStack(spacing: 8) {
                AccentMenu(variant: variant)
                if theme.accentPreset == nil {
                    HexColorField(label: "\(variant.title) accent color", hex: theme.accent) { hex in
                        update { $0.accent = hex; $0.accentChoice = ChromeTheme.custom }
                    }
                }
            }
        }
        AppearanceRow("Background", "Set the color behind app content") {
            HexColorField(label: "\(variant.title) background color", hex: theme.background) { hex in
                update { $0.background = hex }
            }
        }
        AppearanceRow("Foreground", "Choose the main text color") {
            HexColorField(label: "\(variant.title) text color", hex: theme.foreground) { hex in
                update { $0.foreground = hex }
            }
        }
        AppearanceRow("Font", "Set the font for menus and controls", divider: false) { InterfaceFontMenu() }
        advancedHeader
        if advanced { advancedRows(theme) }
    }

    private var advancedHeader: some View {
        VStack(spacing: 0) {
            HStack {
                Button { withAnimation(motion) { advanced.toggle() } } label: {
                    HStack(spacing: 5) {
                        Text("Advanced")
                        Image(systemName: advanced ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .accessibilityValue(advanced ? "Expanded" : "Collapsed")
                Spacer()
                Button("Reset to default") { prefs.resetAppearance() }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
                    .disabled(!prefs.hasAppearanceChanges).opacity(prefs.hasAppearanceChanges ? 1 : 0.55)
                    .padding(.trailing, 8)
            }.padding(.top, 34).padding(.bottom, 14)
            AppearanceDivider()
        }
    }

    @ViewBuilder private func advancedRows(_ theme: ChromeTheme) -> some View {
        AppearanceRow("Contrast", "Separate panels, dividers and secondary text more or less from the background") {
            ContrastSlider(value: theme.contrast) { contrast in update { $0.contrast = contrast } }
        }
        AppearanceRow("Conversation font", "Set the font for chat messages") {
            ChoiceMenu(value: Binding(get: { prefs.conversationTypeface.rawValue }, set: { name in
                if let face = ConversationTypeface(rawValue: name) { prefs.conversationTypeface = face }
            }), choices: ConversationTypeface.allCases.map(\.rawValue),
               title: { ConversationTypeface(rawValue: $0)?.title ?? $0 })
        }
        AppearanceRow("Text size", "Set the size of chat messages") {
            Stepper("\(Int(prefs.textSize)) pt", value: $prefs.textSize, in: 12...20, step: 1).fixedSize()
        }
        AppearanceRow("Reduce motion", "Minimize desktop transitions") {
            Toggle("Reduce motion", isOn: $prefs.reduceMotion).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private func update(_ change: (inout ChromeTheme) -> Void) {
        var theme = prefs.chromeTheme(variant)
        change(&theme)
        prefs.setChromeTheme(theme, for: variant)
    }
}

private struct AppearanceRow<Control: View>: View {
    let title: String
    let detail: String
    let divider: Bool
    @ViewBuilder let control: () -> Control

    init(_ title: String, _ detail: String, divider: Bool = true, @ViewBuilder control: @escaping () -> Control) {
        self.title = title; self.detail = detail; self.divider = divider; self.control = control
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    description.frame(minWidth: 165, idealWidth: 260, maxWidth: .infinity, alignment: .leading)
                    control().fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 9) {
                    description
                    control()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 12)
            if divider { AppearanceDivider() }
        }
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(.secondary)
        }
    }
}

private struct AppearanceDivider: View {
    var body: some View { Rectangle().fill(PanelColor.line).frame(height: 1).opacity(0.7) }
}

/// The three color mode previews from the reference recording.
private struct ColorModePicker: View {
    @EnvironmentObject private var prefs: DesktopPreferences

    var body: some View {
        HStack(spacing: 16) {
            ForEach(["System", "Light", "Dark"], id: \.self) { mode in
                let selected = prefs.appearance == mode
                Button { prefs.appearance = mode } label: { ColorModeCard(mode: mode) }
                    .buttonStyle(.plain)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? PanelColor.accent : PanelColor.line, lineWidth: selected ? 2 : 1)
                    }
                    .azelHelp(mode)
                    .accessibilityLabel("\(mode) color mode")
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

private struct ContrastSlider: View {
    let value: Int
    let commit: (Int) -> Void
    @State private var draft: Double?

    var body: some View {
        HStack(spacing: 10) {
            // Commit on release: each theme change redraws the whole window.
            Slider(value: Binding(get: { draft ?? Double(value) }, set: { draft = $0.rounded() }),
                   in: Double(ChromeTheme.contrastRange.lowerBound)...Double(ChromeTheme.contrastRange.upperBound)) { editing in
                guard !editing, let draft else { return }
                self.draft = nil
                commit(Int(draft))
            }
            .controlSize(.small).frame(width: 150)
            .accessibilityLabel("Contrast")
            Text("\(Int(draft ?? Double(value)))").monospacedDigit().frame(width: 28, alignment: .trailing)
        }
    }
}
