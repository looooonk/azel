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

private struct GroupedPopupSwitchView: View {
    @ObservedObject var model: PopupSwitch
    @State private var groupID = UUID()

    var body: some View {
        VStack(spacing: 120) {
            ForEach([false, true], id: \.self) { second in
                Color.clear.frame(width: 40, height: 40)
                    .azelPopup(isPresented: .constant(model.open == second), edge: .beside) {
                        Color.white.frame(width: 120, height: 40)
                    }
            }
        }
        .popupControlGroup(groupID)
    }
}

extension FilePreviewTests {
    func testGroupedPopupsFadeAtTheirOwnAnchorsAtHalfSpeed() async throws {
        let model = PopupSwitch()
        let size = CGSize(width: 300, height: 300)
        let root = GroupedPopupSwitchView(model: model)
            .padding(20).frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(\.desktopMotion, .linear(duration: 0.5))
        let window = window(root, size: size)
        defer { window.orderOut(nil) }
        try await settle(window, 0.6)

        func brightness(_ image: NSBitmapImageRep, y: CGFloat) throws -> CGFloat {
            let scale = CGFloat(image.pixelsHigh) / size.height
            return try XCTUnwrap(image.colorAt(x: Int(100 * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)).redComponent
        }
        let before = try bitmap(in: window)
        let background = try brightness(before, y: 120)
        XCTAssertGreaterThan(try brightness(before, y: 40), 0.95)
        XCTAssertEqual(try brightness(before, y: 200), background, accuracy: 0.02)

        model.open = true
        // Both surfaces should still be fading past the ordinary 0.5-second duration.
        try await settle(window, 0.6)
        let during = try bitmap(in: window)
        for y: CGFloat in [40, 200] {
            let value = try brightness(during, y: y)
            XCTAssertGreaterThan(value, background + 0.05)
            XCTAssertLessThan(value, 0.95)
        }
        XCTAssertEqual(try brightness(during, y: 120), background, accuracy: 0.02)
        try await settle(window, 0.5)
        let after = try bitmap(in: window)
        XCTAssertEqual(try brightness(after, y: 40), background, accuracy: 0.02)
        XCTAssertGreaterThan(try brightness(after, y: 200), 0.95)
    }

    func testOneClickSwitchesBetweenPinnedUsageMeters() async throws {
        let size = CGSize(width: 420, height: 300)
        let store = DesktopStore()
        let reset = Date().addingTimeInterval(53.5 * 3_600).timeIntervalSince1970
        for harness in Harness.allCases {
            store.usage[harness] = AccountUsage(["secondary": ["usedPercent": 25, "resetsAt": reset,
                                                               "windowDurationMins": 10_080] as JSONObject])
        }
        let root = SidebarUsageMeters()
            .padding(20).frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().hintHost().environment(store).environment(DesktopNavigation())
            .environment(\.desktopMotion, .easeOut(duration: 0.16))
        let window = window(root, size: size)
        defer { window.orderOut(nil) }
        try await settle(window)

        for index in [0, 2, 1, 0] {
            let harness = Harness.allCases[index]
            // Window coordinates start at the bottom. Each meter is 32 pt with a 4 pt gap.
            try click(CGPoint(x: 36, y: size.height - CGFloat(36 + index * 36)), in: window)
            try await settle(window, 0.4)
            let labels = try visibleText(in: window, snapshot: "pinned-usage-" + harness.rawValue).map(\.0)
            XCTAssertTrue(labels.contains { $0.contains(harness.title + " usage") }, "\(labels)")
            XCTAssertTrue(labels.contains { $0.contains("Resets in 2d 5h") }, "\(labels)")
        }
        try click(CGPoint(x: 390, y: 24), in: window)
        // PopupHost fades the outgoing panel at half the supplied speed.
        try await settle(window, 0.45)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Codex usage") })
    }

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
