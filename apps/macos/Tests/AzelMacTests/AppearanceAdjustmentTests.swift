import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testAdvancedAppearanceAdjustments() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let view = AppearanceSettings().padding(24)
            .environment(prefs).environment(\.desktopMotion, nil)
            .font(DesktopFont.font(size: 13)).buttonStyle(ActionButtonStyle())
        let panel = window(view, size: CGSize(width: 720, height: 840))
        defer { panel.orderOut(nil) }
        try click(await renderedCenter("Advanced", in: panel), in: panel)
        let size = try await renderedCenter("Text size", in: panel, snapshot: "appearance-adjustments")
        let initial = prefs.textSize
        try click(CGPoint(x: 683, y: size.y), in: panel)
        try await settle(panel)
        XCTAssertEqual(prefs.textSize, initial + 1)
        let motion = try center("Reduce motion", in: panel)
        try click(CGPoint(x: 680, y: motion.y), in: panel)
        try await settle(panel)
        XCTAssertTrue(prefs.reduceMotion)
        let contrast = try center("Contrast", in: panel)
        try click(CGPoint(x: 649, y: contrast.y), in: panel)
        try await settle(panel)
        XCTAssertGreaterThan(prefs.chromeTheme(.dark).contrast, 90)
    }
}
