import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testSettingsReplacesTheChatWithoutLeavingAnActiveComposer() async throws {
        let navigation = DesktopNavigation()
        let store = DesktopStore()
        store.started = true
        store.draft = "This should be hidden in settings"
        let prefs = DesktopPreferences(directory: try directory())
        let view = WorkspaceView().environment(prefs).environment(store).environment(navigation)
        let window = window(view, size: CGSize(width: 780, height: 510), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        navigation.settings = .general
        try await settle(window, 0.055)
        XCTAssertFalse(window.firstResponder === editor)
        XCTAssertFalse(descendants(of: host).contains(editor))
        _ = try visibleText(in: window, snapshot: "settings-mid-switch")
        navigation.settings = nil
        try await settle(window, 0.055)
        XCTAssertEqual(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.map(\.string), [store.draft])
    }

    func testComposerShortcutFromSettingsRevealsTheEditorOnlyWhenRequested() async throws {
        for width: CGFloat in [820, 1180] {
            let navigation = DesktopNavigation()
            let store = DesktopStore()
            store.started = true
            let prefs = DesktopPreferences(directory: try directory())
            let view = WorkspaceView().environment(prefs).environment(store).environment(navigation)
            let window = window(view, size: CGSize(width: width, height: 590), acceptsKeys: true)
            defer { window.orderOut(nil) }
            try await settle(window)
            navigation.inspector.open(.sources)
            navigation.inspector.pages.maximized = true
            try await settle(window, 0.25)
            navigation.perform(.settings, store: store, prefs: prefs)
            try await settle(window)
            navigation.settings = nil
            try await settle(window)
            XCTAssertTrue(navigation.inspector.pages.maximized)
            navigation.perform(.settings, store: store, prefs: prefs)
            try await settle(window)
            navigation.perform(.composer, store: store, prefs: prefs)
            try await settle(window)
            XCTAssertEqual(navigation.inspector.pages.visible, width >= 1100)
            XCTAssertFalse(navigation.inspector.pages.maximized)
            XCTAssertTrue(window.firstResponder is MessageEditor.Editor)
        }
    }

    func testChangingOrClosingInspectorTabsReleasesTheirTextImmediately() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let navigation = DesktopNavigation()
        let inspector = navigation.inspector
        let store = DesktopStore()
        let file = root.appendingPathComponent("Notes.md")
        let contents = "A block of text in a file"
        try Data(contents.utf8).write(to: file)
        inspector.open(.file(PreviewFile(url: file)))
        let view = ChatWorkspace(inspector: inspector)
            .environment(store).environment(navigation).environment(prefs)
            .environment(\.desktopMotion, .linear(duration: 0.5))
        let window = window(view, size: CGSize(width: 870, height: 510))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func hasText() -> Bool {
            descendants(of: host).compactMap { $0 as? DocumentTextView }.contains { $0.string == contents }
        }
        try await settle(window, 0.4)
        XCTAssertTrue(hasText())
        inspector.open(.sources)
        try await settle(window, 0.08)
        XCTAssertFalse(hasText())
        _ = try visibleText(in: window, snapshot: "inspector-mid-switch")
        inspector.open(.file(PreviewFile(url: file)))
        try await settle(window, 0.55)
        XCTAssertTrue(hasText())
        inspector.pages.toggleVisibility()
        try await settle(window, 0.08)
        XCTAssertFalse(hasText())
        _ = try visibleText(in: window, snapshot: "inspector-mid-close")
    }
}
