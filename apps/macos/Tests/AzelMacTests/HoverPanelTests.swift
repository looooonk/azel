import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class HoverPanelRulesTests: XCTestCase {
    func testPopupHidesThePanelUntilThePointerLeavesTheControl() {
        var rules = HoverPanelRules()
        rules.pointer(inside: true)
        XCTAssertTrue(rules.wantsPanel)

        // Clicking the control opens its popup in place of the panel.
        rules.popup(open: true)
        XCTAssertFalse(rules.wantsPanel)
        // Clicking it again closes the popup. The pointer is still on the control.
        rules.popup(open: false)
        XCTAssertFalse(rules.wantsPanel)

        rules.pointer(inside: false)
        rules.pointer(inside: true)
        XCTAssertTrue(rules.wantsPanel)
    }

    func testPopupClosedAwayFromTheControlLetsTheNextHoverOpenThePanel() {
        var rules = HoverPanelRules()
        rules.pointer(inside: true)
        rules.popup(open: true)
        // The pointer moves into the popup, then a click elsewhere closes it.
        rules.pointer(inside: false)
        XCTAssertFalse(rules.wantsPanel)
        rules.popup(open: false)
        rules.pointer(inside: true)
        XCTAssertTrue(rules.wantsPanel)
    }

    func testPointerReturningWhileThePopupIsOpenStillWaitsForItToLeave() {
        var rules = HoverPanelRules()
        rules.pointer(inside: true)
        rules.popup(open: true)
        rules.pointer(inside: false)
        rules.pointer(inside: true)
        rules.popup(open: false)
        XCTAssertFalse(rules.wantsPanel)
    }
}

@MainActor private final class PopupSwitch: ObservableObject {
    @Published var open = false
}

private struct PopupSwitchView: View {
    @ObservedObject var model: PopupSwitch
    var body: some View {
        Color.clear.frame(width: 40, height: 40)
            .azelPopup(isPresented: $model.open) { Color.white.frame(width: 120, height: 60) }
    }
}

extension FilePreviewTests {
    /// The usage meter swaps its hover panel for the identical popup this way, instead of fading between them.
    func testPopupOpenedWithoutAnimationsSkipsItsFade() async throws {
        let model = PopupSwitch()
        let size = CGSize(width: 300, height: 300)
        let root = PopupSwitchView(model: model).padding(40).frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(\.desktopMotion, .linear(duration: 2))
        let window = window(root, size: size)
        defer { window.orderOut(nil) }
        try await settle(window, 0.2)
        func popupBrightness() throws -> CGFloat {
            let image = try bitmap(in: window)
            let host = try XCTUnwrap(window.contentView)
            // The popup opens 6 pt below its 40 pt anchor at (40, 40).
            let point = CGPoint(x: 100, y: 116)
            let x = Int(point.x / host.bounds.width * CGFloat(image.pixelsWide))
            let y = Int(point.y / host.bounds.height * CGFloat(image.pixelsHigh))
            return image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0
        }
        let background = try popupBrightness()
        XCTAssertLessThan(background, 0.3)

        withTransaction(\.disablesAnimations, true) { model.open = true }
        try await settle(window, 0.1)
        XCTAssertGreaterThan(try popupBrightness(), 0.95)

        withTransaction(\.disablesAnimations, true) { model.open = false }
        try await settle(window, 0.1)
        XCTAssertLessThan(try popupBrightness(), 0.3)

        model.open = true
        try await settle(window, 0.4)
        let fading = try popupBrightness()
        XCTAssertGreaterThan(fading, background + 0.05)
        XCTAssertLessThan(fading, 0.9)
    }
}
