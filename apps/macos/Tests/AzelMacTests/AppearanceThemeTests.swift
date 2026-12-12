import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

/// Theme derivation, persistence and sharing for Settings › Appearance.
@MainActor
final class AppearanceThemeTests: XCTestCase {
    // Preferences publish to a process-wide runtime, so each test that edits a theme restores the
    // standard one for the tests after it.

    func testDefaultSurfacesSoftenContrastAndKeepTheForeground() throws {
        let palette = ThemePalette.standard(.dark)
        XCTAssertEqual(palette.canvas.rgb.hex, "#181818")
        XCTAssertEqual(palette.sidebar.rgb.hex, "#151515")
        XCTAssertEqual(palette.strip.rgb.hex, "#262626", "inspector cards")
        XCTAssertEqual(palette.raised.rgb.hex, "#2a2a2a", "composer")
        XCTAssertEqual(palette.ink.rgb.hex, "#dcdcdc", "body text")
        XCTAssertEqual(palette.accent.rgb.hex, "#006efe")
        XCTAssertEqual(palette.onAccent.rgb, .white)
        XCTAssertLessThan(palette.canvas.rgb.contrastRatio(with: palette.ink.rgb), RGB.black.contrastRatio(with: palette.ink.rgb))
        // Composite translucent roles over the actual canvas.
        func overCanvas(_ color: ThemeColor) -> Int { Int(palette.canvas.rgb.blended(toward: color.rgb, color.alpha).red) }
        XCTAssertEqual(overCanvas(palette.line), 0x28, "dividers and selected rows")
        XCTAssertEqual(overCanvas(palette.hover), 0x28)
        XCTAssertEqual(overCanvas(palette.bubble), 0x1f, "user message bubbles")
        XCTAssertEqual(overCanvas(palette.tertiaryInk), 0x76, "tool rows")

        let light = ThemePalette.standard(.light)
        XCTAssertEqual(light.canvas.rgb.hex, "#f4f4f4")
        XCTAssertEqual(light.ink.rgb.hex, "#171717")
        XCTAssertEqual(light.raised.rgb.hex, "#f1f1f1")
        XCTAssertEqual(light.sidebar.rgb.hex, "#ececec")
        XCTAssertLessThan(light.bubble.alpha, 0.1)
    }

    func testContrastMovesSurfacesAndTextAndKeepsTextLegible() throws {
        func palette(contrast: Int, foreground: String = "#dcdcdc") -> ThemePalette {
            var theme = ChromeTheme.standard(.dark)
            theme.contrast = contrast
            theme.foreground = foreground
            return ThemePalette(theme: theme, variant: .dark)
        }
        let low = palette(contrast: 0), standard = palette(contrast: 50), high = palette(contrast: 100)
        XCTAssertLessThan(low.raised.rgb.red, standard.raised.rgb.red)
        XCTAssertLessThan(standard.raised.rgb.red, high.raised.rgb.red)
        XCTAssertLessThan(low.ink.rgb.red, standard.ink.rgb.red)
        XCTAssertLessThan(standard.ink.rgb.red, high.ink.rgb.red)
        XCTAssertLessThan(low.line.alpha, high.line.alpha)
        XCTAssertLessThan(low.tertiaryInk.alpha, high.tertiaryInk.alpha)

        // An explicit foreground is used as is unless it would be unreadable on the background.
        XCTAssertEqual(palette(contrast: 50, foreground: "#c4c4c4").ink.rgb.hex, "#c4c4c4")
        let unreadable = palette(contrast: 0, foreground: "#050505")
        XCTAssertGreaterThanOrEqual(unreadable.ink.rgb.contrastRatio(with: .black), ThemePalette.minimumTextContrast)
        XCTAssertEqual(ThemePalette.label(on: RGB(hex: "#ffffff")!), .black)
        XCTAssertEqual(ThemePalette.label(on: RGB(hex: "#f6c543")!), .black)
        XCTAssertEqual(ThemePalette.label(on: RGB(hex: "#339cff")!), .white)
    }

    func testThemeColorsResolvePerAppearanceAndFollowEdits() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        var dark = prefs.chromeTheme(.dark)
        dark.background = "#202020"
        prefs.setChromeTheme(dark, for: .dark)

        var environment = EnvironmentValues()
        environment.themeSnapshot = prefs.themeSnapshot
        func resolved(_ color: Color, _ scheme: ColorScheme) -> String {
            environment.colorScheme = scheme
            return RGB(NSColor(Color(color.resolve(in: environment)))).hex
        }
        XCTAssertEqual(resolved(PanelColor.canvas, .dark), "#202020")
        XCTAssertEqual(resolved(PanelColor.canvas, .light), "#f4f4f4", "Light mode keeps its own theme.")
        XCTAssertEqual(resolved(PanelColor.ink, .dark), "#dcdcdc")
        XCTAssertEqual(resolved(PanelColor.ink, .light), "#171717")
        prefs.resetAppearance()
        XCTAssertEqual(resolved(PanelColor.canvas, .dark), "#202020", "Each window resolves its own palette value.")
        environment.themeSnapshot = prefs.themeSnapshot
        XCTAssertEqual(resolved(PanelColor.canvas, .dark), "#181818")
    }

    func testThemeFontAndModeSurviveRelaunchAndReset() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        XCTAssertFalse(prefs.hasAppearanceChanges)
        XCTAssertEqual(prefs.uiFont, "Geist")
        XCTAssertEqual(prefs.themePreset(.dark), .vercel)

        prefs.appearance = "Dark"
        prefs.applyPreset(try XCTUnwrap(ThemePreset.named("nord")), to: .dark)
        var light = prefs.chromeTheme(.light)
        light.foreground = "#222222"
        light.contrast = 70
        prefs.setChromeTheme(light, for: .light)
        prefs.uiFont = nil
        prefs.conversationTypeface = .serif
        XCTAssertTrue(prefs.hasAppearanceChanges)

        let reopened = DesktopPreferences(directory: directory)
        XCTAssertEqual(reopened.colorScheme, .dark)
        XCTAssertEqual(reopened.themePreset(.dark).id, "nord")
        XCTAssertEqual(reopened.chromeTheme(.dark).background, "#2e3440")
        XCTAssertEqual(reopened.chromeTheme(.light).foreground, "#222222")
        XCTAssertEqual(reopened.chromeTheme(.light).contrast, 70)
        XCTAssertNil(reopened.uiFont, "The system font choice persists.")
        XCTAssertNil(ThemeRuntime.shared.uiFont)
        XCTAssertEqual(ThemeRuntime.shared.palette(.dark).canvas.rgb.hex, "#2e3440", "Relaunch publishes the saved theme.")
        XCTAssertEqual(reopened.conversationTypeface, .serif)

        reopened.resetAppearance()
        let reset = DesktopPreferences(directory: directory)
        XCTAssertFalse(reset.hasAppearanceChanges)
        XCTAssertEqual(reset.chromeTheme(.dark), .standard(.dark))
        XCTAssertEqual(reset.chromeTheme(.light), .standard(.light))
        XCTAssertEqual(reset.uiFont, "Geist")
        XCTAssertEqual(reset.conversationTypeface, .interface)
        XCTAssertEqual(reset.colorScheme, .dark, "Reset keeps the color mode.")
        let stored = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: directory.appendingPathComponent("preferences.json")))
        XCTAssertEqual(stored, ["appearance": "Dark"], "Defaults are stored as absent.")
    }

    func testPresetsChangeOnlyTheirColorModeAndKeepContrast() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        var dark = prefs.chromeTheme(.dark)
        dark.contrast = 80
        prefs.setChromeTheme(dark, for: .dark)
        prefs.uiFont = "Menlo"

        prefs.applyPreset(.chatGPT, to: .dark)
        XCTAssertEqual(prefs.chromeTheme(.dark).background, "#181818")
        XCTAssertEqual(prefs.chromeTheme(.dark).accentPreset, .preset)
        XCTAssertEqual(prefs.chromeTheme(.dark).contrast, 80)
        XCTAssertEqual(prefs.chromeTheme(.light), .standard(.light))
        XCTAssertEqual(prefs.uiFont, "Menlo", "Presets without a font keep the interface font.")
        prefs.applyPreset(.vercel, to: .dark)
        XCTAssertEqual(prefs.uiFont, "Geist")
        XCTAssertNil(prefs.chromeTheme(.dark).accentPreset, "The recording shows Vercel's accent as Custom.")

        XCTAssertFalse(ThemePreset.codexThemes(.dark).contains(.chatGPT))
        XCTAssertFalse(ThemePreset.codexThemes(.dark).contains { $0.id == "proof" }, "Proof has no dark palette.")
        XCTAssertTrue(ThemePreset.codexThemes(.light).contains { $0.id == "proof" })
        XCTAssertEqual(ThemePreset.codexThemes(.dark).prefix(4).map(\.title), ["Absolutely", "Ayu", "Catppuccin", "Dracula"])
        XCTAssertEqual(Set(ThemePreset.all.map(\.id)).count, ThemePreset.all.count)
    }

    func testOldDefaultForegroundMigratesOnceAndPreservesTheAccent() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var old = ChromeTheme.standard(.dark)
        old.foreground = "#ededed"
        old.accent = "#ff9000"
        let file = directory.appendingPathComponent("preferences.json")
        try JSONEncoder().encode(["theme.dark": old.encoded]).write(to: file)

        let prefs = DesktopPreferences(directory: directory)
        XCTAssertEqual(prefs.chromeTheme(.dark).foreground, ChromeTheme.standard(.dark).foreground)
        XCTAssertEqual(prefs.chromeTheme(.dark).accent, old.accent)
        prefs.setChromeTheme(old, for: .dark)
        XCTAssertEqual(DesktopPreferences(directory: directory).chromeTheme(.dark), old)
    }

    func testAccentCustomizedOnOlderBuildPicksUpBothNewSurfaces() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = ["darkForegroundVersion": "2"]
        for variant in ThemeVariant.allCases {
            var old = ChromeTheme.standard(variant)
            old.background = variant == .dark ? "#000000" : "#ffffff"
            old.accent = "#ee7c37"
            values["theme.\(variant.rawValue)"] = old.encoded
        }
        try JSONEncoder().encode(values).write(to: directory.appendingPathComponent("preferences.json"))
        let prefs = DesktopPreferences(directory: directory)
        for variant in ThemeVariant.allCases {
            let theme = prefs.chromeTheme(variant)
            XCTAssertEqual(theme.background, ChromeTheme.standard(variant).background)
            XCTAssertEqual(theme.foreground, ChromeTheme.standard(variant).foreground)
            XCTAssertEqual(theme.accent, "#ee7c37")
        }
        var custom = prefs.chromeTheme(.dark)
        custom.background = "#000000"
        prefs.setChromeTheme(custom, for: .dark)
        XCTAssertEqual(DesktopPreferences(directory: directory).chromeTheme(.dark), custom)
    }

    func testLegacyAccentMigratesToBothColorModes() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("preferences.json")
        try JSONEncoder().encode(["appearance": "Light", "accent": "Green"]).write(to: file)
        let prefs = DesktopPreferences(directory: directory)
        XCTAssertEqual(prefs.chromeTheme(.dark).accent, "#53b559")
        XCTAssertEqual(prefs.chromeTheme(.light).accentPreset, .green)
        XCTAssertNil(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))["accent"])

        try JSONEncoder().encode(["accent": "Coral"]).write(to: file)
        XCTAssertEqual(DesktopPreferences(directory: directory).chromeTheme(.dark), .standard(.dark))
    }

    func testCopiedThemesImportIntoTheSameColorModeOnly() throws {
        let directories = [AppearanceTestSupport.temporaryDirectory(), AppearanceTestSupport.temporaryDirectory()]
        defer {
            for directory in directories { try? FileManager.default.removeItem(at: directory) }
            AppearanceTestSupport.restoreStandardTheme()
        }
        let source = DesktopPreferences(directory: directories[0])
        source.applyPreset(try XCTUnwrap(ThemePreset.named("dracula")), to: .dark)
        var dark = source.chromeTheme(.dark)
        dark.contrast = 64
        source.setChromeTheme(dark, for: .dark)
        source.uiFont = nil
        let copied = source.exportTheme(.dark)
        XCTAssertTrue(copied.hasPrefix(ThemeShare.prefix))
        XCTAssertFalse(copied.contains("codex"))

        let target = DesktopPreferences(directory: directories[1])
        try target.importTheme("  \(copied)\n", into: .dark)
        XCTAssertEqual(target.chromeTheme(.dark), source.chromeTheme(.dark))
        XCTAssertEqual(target.themePreset(.dark).id, "dracula")
        XCTAssertNil(target.uiFont)

        XCTAssertThrowsError(try target.importTheme(copied, into: .light)) { error in
            XCTAssertEqual(error as? ThemeShare.Failure, .otherVariant(.dark))
        }
        for text in ["", "#000000", "azel-theme-v1:", "azel-theme-v1:not base64!", ThemeShare.prefix + "e30"] {
            XCTAssertThrowsError(try target.importTheme(text, into: .dark), text) { error in
                XCTAssertEqual(error as? ThemeShare.Failure, .unreadable)
            }
        }
        XCTAssertEqual(target.chromeTheme(.light), .standard(.light), "Failed imports change nothing.")
    }

    func testSavedBundledFontResolvesWithoutOpeningThePicker() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        for family in ["Open Sans", "Satoshi Variable", "Geist"] {
            prefs.uiFont = family
            let restored = DesktopPreferences(directory: directory)
            XCTAssertEqual(restored.uiFont, family)
            XCTAssertEqual(DesktopFont.family, family)
            XCTAssertEqual(DesktopFont.editorFont(size: 14)?.familyName, family)
        }
    }

    func testGeistShipsWithItsLicense() throws {
        XCTAssertTrue(DesktopFont.installedFamilies().contains("Geist"))
        XCTAssertNotNil(DesktopFont.appKitFont(family: "Geist", size: 13))
        XCTAssertEqual(DesktopFont.installedFamily("geist"), "Geist")
        XCTAssertNil(DesktopFont.installedFamily("No Such Family 1234"))
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AzelMac/Resources/Geist")
        let license = try String(contentsOf: resources.appendingPathComponent("OFL.txt"), encoding: .utf8)
        XCTAssertTrue(license.localizedCaseInsensitiveContains("SIL Open Font License"))
        for style in ["Variable", "VariableItalic"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: resources.appendingPathComponent("Geist-\(style).ttf").path))
        }
    }

    func testConversationTextFollowsTheInterfaceFontUntilOverridden() throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        XCTAssertEqual(prefs.conversationTypeface, .interface)
        XCTAssertEqual(prefs.conversationTypeface.appKitFont(size: 15).familyName, "Geist")
        prefs.uiFont = "Menlo"
        XCTAssertEqual(prefs.conversationTypeface.appKitFont(size: 15).familyName, "Menlo")
        prefs.uiFont = nil
        XCTAssertEqual(prefs.conversationTypeface.appKitFont(size: 15).familyName, NSFont.systemFont(ofSize: 15).familyName)
        prefs.conversationTypeface = .openSans
        XCTAssertEqual(prefs.conversationTypeface.appKitFont(size: 15).familyName, "Open Sans")
        XCTAssertEqual(ConversationTypeface.interface.title, "Use interface font")
    }
}

enum AppearanceTestSupport {
    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("azel-appearance-\(UUID().uuidString)", isDirectory: true)
    }

    static func restoreStandardTheme() {
        ThemeRuntime.shared.apply(.init(light: .standard(.light), dark: .standard(.dark), uiFont: DesktopFont.standardFamily))
    }
}
