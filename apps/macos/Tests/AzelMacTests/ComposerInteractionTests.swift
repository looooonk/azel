import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class ComposerInteractionTests: XCTestCase {
    func testModelListFitsAllShortCatalogRowsAndCapsLongCatalogs() throws {
        _ = NSApplication.shared
        let models = try (1...20).map { n in
            try XCTUnwrap(ModelChoice(["model": "model-\(n)", "displayName": "Model \(n)"]))
        }
        func height<V: View>(_ view: V) -> CGFloat {
            NSHostingView(rootView: view.font(DesktopFont.font(size: 12)).frame(width: 232)).fittingSize.height
        }
        let short = Array(models.prefix(8))
        let rows = VStack(spacing: 1) {
            ForEach(short) { model in
                SelectRow(title: model.name, selected: model.id == short[0].id) {}
            }
        }
        XCTAssertEqual(height(ModelList(models: short, selected: short[0].id) { _ in }), height(rows), accuracy: 1)
        XCTAssertEqual(height(ModelList(models: models, selected: models[0].id) { _ in }), 315, accuracy: 1)
    }

    func testFastModeAndEffortPanelInSmallWindow() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let size = CGSize(width: 720, height: 480)
        store.models = try (0..<20).map { n in
            try XCTUnwrap(ModelChoice(["model": "gpt-6.\(20 - n)-astra", "displayName": "GPT-6.\(20 - n)-Astra",
                                       "supportedReasoningEfforts": ["low", "xhigh", "ultra"].map { ["reasoningEffort": $0] },
                                       "serviceTiers": n == 0 ? [["id": "priority"]] : []]))
        }
        store.chooseModel(store.models[0].id)
        let root = VStack { Spacer(); ComposerView().padding(16) }.frame(width: size.width, height: size.height)
            .background(PanelColor.canvas).popupHost().environmentObject(store).environmentObject(prefs)
            .environmentObject(DesktopNavigation()).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(90))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func click(_ x: CGFloat, _ y: CGFloat) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            window.sendEvent(try event(.leftMouseDown))
            window.sendEvent(try event(.leftMouseUp))
        }
        func snapshot(_ name: String) throws {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let dir = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            }
        }
        try await settle()
        try click(585, 37)
        try await settle()
        try snapshot("compact-picker")
        try click(440, 118)
        try await settle()
        XCTAssertTrue(store.fastMode, "The bolt toggles fast mode without dismissing the panel.")
        try click(640, 78)
        try await settle()
        XCTAssertEqual(store.effort, "ultra")
        try snapshot("compact-fast-ultra")
        try click(535, 108)
        try await settle()
        try snapshot("compact-model-list")
        // The second row is above the anchor at the minimum supported window height.
        try click(532, 339)
        try await settle()
        XCTAssertEqual(store.model, store.models[1].id)
        XCTAssertFalse(store.fastMode, "Changing to a standard-speed model clears the fast override.")
        store.chooseModel(store.models[0].id)
        try await settle()
        try click(100, 295)
        try await settle()
        try click(440, 118)
        XCTAssertFalse(store.fastMode, "Clicking the canvas dismisses the picker.")
        try click(585, 37)
        try await settle()
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        if !window.performKeyEquivalent(with: escape) { window.sendEvent(escape) }
        try await settle()
        try click(440, 118)
        XCTAssertFalse(store.fastMode, "Escape dismisses the picker.")
    }
}
