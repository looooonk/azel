import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

/// Clicks and keys sent to the Appearance controls in real windows at the supported sizes.
@MainActor
final class AppearanceInteractionTests: XCTestCase {
    /// The minimum window, a short minimum-height one, and the default width.
    private static let windows = [CGSize(width: 720, height: 775), CGSize(width: 720, height: 480),
                                  CGSize(width: 1180, height: 775)]

    func testThemeMenuAndSubmenuStayInTheWindowAndDismiss() async throws {
        _ = NSApplication.shared
        for size in Self.windows { try await checkThemeMenu(in: size) }
    }

    private func checkThemeMenu(in size: CGSize) async throws {
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory); AppearanceTestSupport.restoreStandardTheme() }
        let prefs = DesktopPreferences(directory: directory)
        // Where Settings › Appearance puts the control: the trailing edge of the content column,
        // in the row below the color mode cards.
        let trailing = AppearanceTestSupport.settingsTrailingEdge(windowWidth: size.width)
        let button = CGRect(x: trailing - ThemePresetMenu.size.width, y: 279,
                            width: ThemePresetMenu.size.width, height: ThemePresetMenu.size.height)
        let root = ZStack(alignment: .topLeading) {
            PanelColor.canvas
            ThemePresetMenu(variant: .dark).padding(.leading, button.minX).padding(.top, button.minY)
        }
        .frame(width: size.width, height: size.height)
        .popupHost()
        .environmentObject(prefs).environment(\.colorScheme, .dark).environment(\.desktopMotion, nil)
        let window = TestWindow(root, size: size)
        defer { window.close() }
        try await window.settle()

        let column = ThemePresetMenu.columnWidth, row = ThemePresetMenu.rowHeight
        let menu = trailing - column
        let menuTop = button.maxY + 6
        let chatGPTRow = CGPoint(x: menu + column / 2, y: menuTop + 5 + row / 2)
        try await window.click(button.midX, button.midY)
        try await window.click(menu + column / 2, chatGPTRow.y + row + 2)

        // The submenu opens toward the leading side, and a short window moves the menu up
        // rather than letting the list run past the bottom edge.
        let listHeight = min(330, CGFloat(ThemePreset.codexThemes(.dark).count) * (row + 2) + 8)
        let expandedTop = min(menuTop, size.height - 6 - listHeight)
        let submenu = menu - 1 - column
        XCTAssertGreaterThanOrEqual(submenu, 6, "\(size)")
        XCTAssertLessThanOrEqual(expandedTop + listHeight, size.height - 6, "\(size)")
        let firstPreset = CGPoint(x: submenu + column / 2, y: expandedTop + 5 + row / 2)
        XCTAssertGreaterThan(try window.pixel(submenu + 3, firstPreset.y).red, 10, "The submenu panel draws at \(size).")
        try await window.click(firstPreset.x, firstPreset.y)
        XCTAssertEqual(prefs.themePreset(.dark).id, "absolutely", "\(size)")
        XCTAssertEqual(prefs.chromeTheme(.dark).background, "#2d2d2b")

        try await window.click(button.midX, button.midY)
        try await window.escape()
        try await window.click(chatGPTRow.x, chatGPTRow.y)
        XCTAssertEqual(prefs.themePreset(.dark).id, "absolutely", "Escape closes the menu at \(size).")

        try await window.click(button.midX, button.midY)
        try await window.click(20, size.height - 20)
        try await window.click(chatGPTRow.x, chatGPTRow.y)
        XCTAssertEqual(prefs.themePreset(.dark).id, "absolutely", "An outside click closes the menu at \(size).")

        try await window.click(button.midX, button.midY)
        try await window.click(chatGPTRow.x, chatGPTRow.y)
        XCTAssertEqual(prefs.themePreset(.dark), .chatGPT, "\(size)")
        XCTAssertEqual(prefs.chromeTheme(.dark).background, "#181818")
    }

    func testColorPickerStaysInTheWindowCommitsAndDismisses() async throws {
        _ = NSApplication.shared
        for size in Self.windows {
            let trailing = AppearanceTestSupport.settingsTrailingEdge(windowWidth: size.width)
            // Settings' trailing column, the window's leading edge, and close to the bottom edge.
            for origin in [CGPoint(x: trailing - HexColorField.size.width, y: 380), CGPoint(x: 10, y: 150),
                           CGPoint(x: trailing - HexColorField.size.width, y: size.height - 40)] {
                try await checkColorPicker(in: size, field: origin)
            }
        }
    }

    private func checkColorPicker(in size: CGSize, field: CGPoint) async throws {
        let commits = CommitLog()
        let root = ZStack(alignment: .topLeading) {
            PanelColor.canvas
            HexColorField(label: "Dark background color", hex: "#000000") { commits.values.append($0) }
                .padding(.leading, field.x).padding(.top, field.y)
        }
        .frame(width: size.width, height: size.height)
        .popupHost()
        .environment(\.colorScheme, .dark).environment(\.desktopMotion, nil)
        let window = TestWindow(root, size: size)
        defer { window.close() }
        try await window.settle()

        // The swatch sits 9 pt inside the field; the picker aligns to its trailing edge.
        let swatch = CGRect(x: field.x + 9, y: field.y + (HexColorField.size.height - 13) / 2, width: 13, height: 13)
        let panel = CGSize(width: ColorPlane.plane.width + 2 * ColorPlane.inset,
                           height: ColorPlane.plane.height + 20 + 2 * ColorPlane.inset)
        let placement = PopupPlacement(anchor: swatch, edge: .below, trailing: true)
        let origin = placement.origin(panel: panel, window: size)
        XCTAssertGreaterThanOrEqual(origin.x, 6)
        XCTAssertLessThanOrEqual(origin.x + panel.width, size.width - 6)
        XCTAssertLessThanOrEqual(origin.y + panel.height, size.height - 6)
        let center = CGPoint(x: origin.x + ColorPlane.inset + ColorPlane.plane.width / 2,
                             y: origin.y + ColorPlane.inset + ColorPlane.plane.height / 2)

        try await window.click(swatch.midX, swatch.midY)
        try await window.click(center.x, center.y)
        let picked = try XCTUnwrap(commits.values.last.flatMap(RGB.init(hex:)), "No color at \(size), field \(field).")
        // Half saturation and half brightness of red, the hue black starts from.
        XCTAssertEqual(picked.red, 128, accuracy: 4)
        XCTAssertEqual(picked.green, 64, accuracy: 4)
        XCTAssertEqual(picked.blue, 64, accuracy: 4)

        try await window.escape()
        try await window.click(center.x, center.y)
        XCTAssertEqual(commits.values.count, 1, "Escape closes the picker at \(size), field \(field).")
    }

    func testThemeHostFollowsColorModesAndRedrawsThemeEdits() async throws {
        _ = NSApplication.shared
        let appAppearance = NSApp.appearance
        let directory = AppearanceTestSupport.temporaryDirectory()
        defer {
            NSApp.appearance = appAppearance
            try? FileManager.default.removeItem(at: directory)
            AppearanceTestSupport.restoreStandardTheme()
        }
        let prefs = DesktopPreferences(directory: directory)
        prefs.appearance = "Dark"
        let size = CGSize(width: 240, height: 200)
        var choseOpenItem = false
        let content = HStack(spacing: 0) {
            Rectangle().fill(PanelColor.canvas)
            // AppKit's offscreen bitmap can use a calibrated backing space. Compare to an
            // explicit sRGB fill in the same render rather than assuming a display profile.
            ForEach([24, 32, 244], id: \.self) { value in
                let channel = Double(value) / 255
                Rectangle().fill(Color(.sRGB, red: channel, green: channel, blue: channel))
            }
        }
        .overlay(alignment: .topLeading) {
            PopupButton(title: "Palette", width: 100) { Text("Palette").frame(width: 80, height: 24) } rows: { dismiss in
                SelectRow(title: "Done") { choseOpenItem = true; dismiss() }
            }
        }
        .popupHost().themeHost(prefs)
        let window = TestWindow(content, size: size, appearance: nil)
        defer { window.close() }
        func assertCanvas(referenceX: CGFloat, _ message: String) throws {
            let pixel = try window.pixel(30, 150)
            let expected = try window.pixel(referenceX, 150)
            for (channel, reference) in zip([pixel.red, pixel.green, pixel.blue], [expected.red, expected.green, expected.blue]) {
                XCTAssertEqual(channel, reference, accuracy: 2, message)
            }
        }
        try await window.settle()
        XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        try assertCanvas(referenceX: 90, "dark canvas")

        // A theme edit redraws existing views and preserves controls that are open.
        try await window.click(40, 12)
        var dark = prefs.chromeTheme(.dark)
        dark.background = "#202020"
        prefs.setChromeTheme(dark, for: .dark)
        try await window.settle()
        try assertCanvas(referenceX: 150, "edited dark canvas")
        try await window.click(40, 48)
        XCTAssertTrue(choseOpenItem, "The same menu remains usable across the palette change.")

        prefs.appearance = "Light"
        try await window.settle()
        XCTAssertEqual(NSApp.appearance?.name, .aqua)
        try assertCanvas(referenceX: 210, "light canvas")

        prefs.appearance = "System"
        try await window.settle()
        XCTAssertNil(NSApp.appearance, "System follows macOS.")
    }
}

private final class CommitLog {
    var values: [String] = []
}

/// An offscreen window that receives synthesized events. Points are measured from the
/// top-left corner, as SwiftUI lays out.
@MainActor
private final class TestWindow {
    private let window: NSWindow
    private let host: NSView
    private let size: CGSize

    init<Content: View>(_ content: Content, size: CGSize, appearance: NSAppearance.Name? = .darkAqua) {
        self.size = size
        host = NSHostingView(rootView: content)
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance.flatMap(NSAppearance.init(named:))
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
    }

    func close() { window.orderOut(nil) }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(220))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func click(_ x: CGFloat, _ y: CGFloat) async throws {
        try clickTestWindow(window, at: CGPoint(x: x, y: size.height - y))
        try await settle()
    }

    func escape() async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        try await settle()
    }

    func pixel(_ x: CGFloat, _ y: CGFloat) throws -> RGB {
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let px = Int(x / size.width * CGFloat(image.pixelsWide))
        let py = Int(y / size.height * CGFloat(image.pixelsHigh))
        return RGB(try XCTUnwrap(image.colorAt(x: px, y: py)))
    }
}

extension AppearanceTestSupport {
    /// The trailing edge of Settings controls: after the 51 pt rail and the default 238 pt
    /// sidebar, the content column is at most 720 pt wide, centered, with 30 pt side padding.
    static func settingsTrailingEdge(windowWidth: CGFloat) -> CGFloat {
        let detail = windowWidth - 51 - 238
        return 51 + 238 + (detail + min(detail, 720)) / 2 - 30
    }
}
