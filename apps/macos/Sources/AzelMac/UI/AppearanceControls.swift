import AppKit
import SwiftUI

/// The theme preset dropdown: ChatGPT, plus the other presets in a submenu.
///
/// The app's popup host keeps the menu inside the window and closes it on Escape or an outside
/// click. Settings controls sit at the trailing edge, so the submenu opens toward the leading
/// side, and the menu itself stays under the pointer while it grows.
struct ThemePresetMenu: View {
    @Environment(DesktopPreferences.self) private var prefs
    let variant: ThemeVariant
    @State private var open = false
    @State private var submenu = false

    static let size = CGSize(width: 176, height: 28)
    static let columnWidth: CGFloat = 242
    static let rowHeight: CGFloat = 32

    var body: some View {
        let current = prefs.themePreset(variant)
        Button { open.toggle() } label: {
            HStack(spacing: 7) {
                ThemeBadge(colors: current.colors(variant) ?? ThemePreset.chatGPT.colors(variant))
                Text(current.title).lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.leading, 5).padding(.trailing, 11)
            .frame(width: Self.size.width, height: Self.size.height)
            .contentShape(Capsule())
            .overlay { Capsule().strokeBorder(PanelColor.line) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Theme")
        .accessibilityValue(current.title)
        .azelPopup(isPresented: $open, trailing: true) { menu(current) }
        .onChange(of: open) { _, open in if !open { submenu = false } }
    }

    private func menu(_ current: ThemePreset) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if submenu {
                presets(current)
                Rectangle().fill(PanelColor.line).frame(width: 1)
            }
            VStack(spacing: 2) {
                MenuChoiceRow(title: ThemePreset.chatGPT.title, selected: current == .chatGPT) {
                    ThemeBadge(colors: ThemePreset.chatGPT.colors(variant))
                } action: { choose(.chatGPT) }
                .onHover { if $0 { submenu = false } }
                MenuChoiceRow(title: "Codex themes", selected: false, active: submenu, submenu: true) {
                    ThemeBadge(colors: nil)
                } action: { submenu.toggle() }
                .onHover { if $0 { submenu = true } }
                .accessibilityValue(submenu ? "Expanded" : "Collapsed")
            }
            .padding(5)
            .frame(width: Self.columnWidth)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func presets(_ current: ThemePreset) -> some View {
        let presets = ThemePreset.codexThemes(variant)
        let height = min(330, CGFloat(presets.count) * (Self.rowHeight + 2) + 8)
        return ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(presets) { preset in
                    MenuChoiceRow(title: preset.title, selected: preset == current) {
                        ThemeBadge(colors: preset.colors(variant))
                    } action: { choose(preset) }
                }
            }.padding(5)
        }
        // In a short window the list scrolls in less height rather than running offscreen.
        .frame(width: Self.columnWidth)
        .frame(minHeight: 0, idealHeight: height, maxHeight: height)
    }

    private func choose(_ preset: ThemePreset) {
        open = false
        prefs.applyPreset(preset, to: variant)
    }
}

/// “Aa” in a preset's accent on its background, as the theme menu previews each preset.
private struct ThemeBadge: View {
    /// `nil` draws a neutral badge in the current theme's colors.
    let colors: ThemePreset.Colors?

    var body: some View {
        Text("Aa")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(colors.flatMap { RGB(hex: $0.accent)?.color } ?? PanelColor.ink)
            .frame(width: 20, height: 20)
            .background(colors.flatMap { RGB(hex: $0.background)?.color } ?? PanelColor.raised, in: Circle())
            .overlay { Circle().strokeBorder(PanelColor.line) }
            .accessibilityHidden(true)
    }
}

private struct MenuChoiceRow<Leading: View>: View {
    let title: String
    let selected: Bool
    var active = false
    var submenu = false
    @ViewBuilder let leading: () -> Leading
    let action: () -> Void

    var body: some View {
        PopupMenuButton(selected: selected, action: action) {
            HStack(spacing: 9) {
                leading()
                Text(title).lineLimit(1)
                Spacer(minLength: 8)
                if submenu {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                } else if selected {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                }
            }
            .padding(.horizontal, 7).frame(height: ThemePresetMenu.rowHeight)
        }
        .buttonStyle(HoverButtonStyle(active: active))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The named accents, the theme's own accent, or a custom color.
struct AccentMenu: View {
    @Environment(DesktopPreferences.self) private var prefs
    let variant: ThemeVariant
    @State private var open = false

    var body: some View {
        let theme = prefs.chromeTheme(variant)
        let title = theme.accentPreset?.title(variant) ?? "Custom"
        Button { open.toggle() } label: { PillLabel(title: title) }
            .buttonStyle(HoverButtonStyle(active: open, radius: 14))
            .accessibilityLabel("Accent")
            .accessibilityValue(title)
            .azelPopup(isPresented: $open, trailing: true) {
                VStack(spacing: 1) {
                    ForEach(AccentChoice.allCases, id: \.self) { choice in
                        let hex = choice.hex(variant, preset: prefs.themePreset(variant))
                        MenuChoiceRow(title: choice.title(variant), selected: theme.accentPreset == choice) {
                            Swatch(hex: hex)
                        } action: { choose(choice, hex: hex) }
                    }
                    MenuChoiceRow(title: "Custom", selected: theme.accentPreset == nil) {
                        Swatch(hex: theme.accent)
                    } action: { choose(nil, hex: theme.accent) }
                }
                .padding(5).frame(width: 190)
            }
    }

    private func choose(_ choice: AccentChoice?, hex: String) {
        open = false
        var theme = prefs.chromeTheme(variant)
        theme.accent = hex
        theme.accentChoice = choice?.rawValue ?? ChromeTheme.custom
        prefs.setChromeTheme(theme, for: variant)
    }
}

/// The interface font: the system font, or any family installed on this Mac.
struct InterfaceFontMenu: View {
    @Environment(DesktopPreferences.self) private var prefs
    @State private var open = false
    @State private var families: [String] = []

    private static let systemTitle = "System"

    var body: some View {
        let title = prefs.uiFont ?? Self.systemTitle
        Button { open.toggle() } label: { PillLabel(title: title) }
            .buttonStyle(HoverButtonStyle(active: open, radius: 14))
            .accessibilityLabel("Font")
            .accessibilityValue(title)
            .azelPopup(isPresented: $open, trailing: true) {
                ScrollView {
                    VStack(spacing: 1) {
                        SelectRow(title: Self.systemTitle, selected: prefs.uiFont == nil) { choose(nil) }
                        Divider().padding(.vertical, 4).padding(.horizontal, 6)
                        LazyVStack(spacing: 1) {
                            ForEach(families, id: \.self) { family in
                                SelectRow(title: family, selected: prefs.uiFont == family) { choose(family) }
                            }
                        }
                    }.padding(5)
                }
                .frame(width: 240)
                .frame(minHeight: 0, idealHeight: 380, maxHeight: 380)
                // Listing fonts touches every installed family, so wait until the menu opens.
                .onAppear { if families.isEmpty { families = DesktopFont.installedFamilies() } }
            }
    }

    private func choose(_ family: String?) {
        open = false
        prefs.uiFont = family
    }
}

/// A `#RRGGBB` field with a swatch that opens a color picker.
///
/// Typing commits as soon as six hex digits are entered; anything incomplete reverts when the
/// field loses focus or Return is pressed.
struct HexColorField: View {
    var showPicker: (() -> Void)?
    let label: String
    let hex: String
    let commit: (String) -> Void
    @State private var draft = ""
    @State private var picking = false
    @FocusState private var focused: Bool

    static let size = CGSize(width: 96, height: 28)

    var body: some View {
        HStack(spacing: 7) {
            Button {
                if let showPicker { showPicker() } else { picking.toggle() }
            } label: { Swatch(hex: hex) }
                .buttonStyle(.plain)
                .accessibilityLabel("Choose \(label)")
                .azelPopup(isPresented: $picking, trailing: true) {
                    ColorPlane(hex: hex) { picked in commit(picked) }
                }
            TextField(label, text: $draft)
                .textFieldStyle(.plain)
                .labelsHidden()
                .focused($focused)
                .onSubmit { draft = Self.display(hex) }
                .onChange(of: draft) { _, text in accept(text) }
                .onChange(of: focused) { _, focused in if !focused { draft = Self.display(hex) } }
        }
        .padding(.horizontal, 9)
        .frame(width: Self.size.width, height: Self.size.height)
        .overlay { Capsule().strokeBorder(PanelColor.line) }
        .onAppear { draft = Self.display(hex) }
        .onChange(of: hex) { _, hex in
            if RGB(hex: draft)?.hex != hex { draft = Self.display(hex) }
        }
    }

    private func accept(_ text: String) {
        let digits = String(text.uppercased().filter(\.isHexDigit).prefix(6))
        let cleaned = "#" + digits
        if cleaned != text { draft = cleaned; return }
        // Only typing commits; drafts replaced to follow `hex` are already current.
        guard focused, digits.count == 6, let rgb = RGB(hex: cleaned), rgb.hex != hex else { return }
        commit(rgb.hex)
    }

    static func display(_ hex: String) -> String { hex.uppercased() }
}

/// A saturation and brightness square over a hue bar. A drag commits the selected color when it ends.
struct ColorPlane: View {
    let commit: (String) -> Void
    @State private var hue: Double
    @State private var saturation: Double
    @State private var brightness: Double

    static let plane = CGSize(width: 190, height: 128)
    static let inset: CGFloat = 12

    init(hex: String, commit: @escaping (String) -> Void) {
        self.commit = commit
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        (RGB(hex: hex) ?? .black).nsColor.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        _hue = State(initialValue: h)
        _saturation = State(initialValue: s)
        _brightness = State(initialValue: b)
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color(hue: hue, saturation: 1, brightness: 1)
                LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
            }
            .frame(width: Self.plane.width, height: Self.plane.height)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(alignment: .topLeading) {
                Marker().offset(x: saturation * Self.plane.width - 6, y: (1 - brightness) * Self.plane.height - 6)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    saturation = Self.unit(drag.location.x, Self.plane.width)
                    brightness = 1 - Self.unit(drag.location.y, Self.plane.height)
                }
                .onEnded { _ in send() })
            .accessibilityLabel("Saturation and brightness")
            LinearGradient(colors: stride(from: 0.0, through: 1, by: 1 / 6).map { Color(hue: $0, saturation: 1, brightness: 1) },
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.plane.width, height: 10)
                .clipShape(Capsule())
                .overlay(alignment: .leading) { Marker().offset(x: hue * Self.plane.width - 6) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { hue = Self.unit($0.location.x, Self.plane.width) }
                    .onEnded { _ in send() })
                .accessibilityLabel("Hue")
        }
        .padding(Self.inset)
    }

    private func send() {
        commit(RGB(NSColor(colorSpace: .sRGB, hue: hue, saturation: saturation, brightness: brightness, alpha: 1)).hex)
    }

    private static func unit(_ value: CGFloat, _ length: CGFloat) -> Double { min(1, max(0, value / length)) }

    private struct Marker: View {
        var body: some View {
            Circle().strokeBorder(.white, lineWidth: 2).frame(width: 12, height: 12)
                .shadow(color: .black.opacity(0.4), radius: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct Swatch: View {
    let hex: String

    var body: some View {
        Circle().fill(RGB(hex: hex)?.color ?? .clear)
            .frame(width: 13, height: 13)
            .overlay { Circle().strokeBorder(PanelColor.line) }
    }
}

private struct PillLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11).frame(height: 28)
        .overlay { Capsule().strokeBorder(PanelColor.line) }
    }
}

/// Pastes a theme copied with `ThemeCopyButton` into the color mode on screen.
struct ThemeImportButton: View {
    @Environment(DesktopPreferences.self) private var prefs
    let variant: ThemeVariant
    @State private var open = false
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        SymbolButton(title: "Import theme", symbol: "tray.and.arrow.down", side: 26) {
            text = ""
            error = nil
            open.toggle()
        }
        .azelPopup(isPresented: $open, trailing: true) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Import \(variant.rawValue) theme").fontWeight(.medium)
                TextField("Paste a theme copied from Azel", text: $text, axis: .vertical)
                    .lineLimit(3...5).azelInput()
                if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Spacer()
                    Button("Cancel") { open = false }
                    Button("Import", action: importTheme)
                        .keyboardShortcut(.defaultAction)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12).frame(width: 300)
        }
    }

    private func importTheme() {
        do {
            try prefs.importTheme(text, into: variant)
            open = false
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Copies the color mode's theme so it can be imported again or shared.
struct ThemeCopyButton: View {
    @Environment(DesktopPreferences.self) private var prefs
    let variant: ThemeVariant
    @State private var copied = false

    var body: some View {
        SymbolButton(title: copied ? "Copied" : "Copy theme", symbol: copied ? "checkmark" : "square.on.square", side: 26) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prefs.exportTheme(variant), forType: .string)
            copied = true
        }
        .task(id: copied) {
            guard copied else { return }
            // Cancellation only means the button went away, and resetting is harmless then.
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }
}

/// A miniature window in the light or dark theme, or both side by side for System.
struct ColorModeCard: View {
    @Environment(\.themeSnapshot) private var theme
    let mode: String

    var body: some View {
        let palette = theme ?? ThemeRuntime.shared.snapshot
        HStack(spacing: 0) {
            if mode != "Dark" { Miniature(palette: palette.light) }
            if mode != "Light" { Miniature(palette: palette.dark) }
        }
        .frame(width: 80, height: 58)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private struct Miniature: View {
        let palette: ThemePalette

        var body: some View {
            HStack(spacing: 0) {
                palette.sidebar.rgb.color.frame(width: 11)
                VStack(alignment: .leading, spacing: 5) {
                    line(palette.tertiaryInk, width: 0.55)
                    line(palette.ink, width: 0.85)
                    line(palette.accent, width: 0.7)
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(palette.raised.rgb.color)
                        .overlay {
                            RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Color(nsColor: palette.line.nsColor))
                        }
                        .frame(height: 9)
                }
                .padding(.horizontal, 7).padding(.vertical, 9)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas.rgb.color)
        }

        private func line(_ color: ThemeColor, width: CGFloat) -> some View {
            GeometryReader { proxy in
                Capsule().fill(Color(nsColor: color.nsColor)).frame(width: proxy.size.width * width)
            }.frame(height: 3)
        }
    }
}
