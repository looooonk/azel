import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testFullWidthInspectorBlocksTypingUntilComposerIsRevealed() async throws {
        for width: CGFloat in [510, 960] {
            let prefs = DesktopPreferences(directory: try directory())
            let store = DesktopStore()
            let navigation = DesktopNavigation()
            let inspector = navigation.inspector
            store.draft = "keep this draft"
            let root = ChatWorkspace(inspector: inspector)
                .environment(store).environment(navigation).environment(prefs).environment(\.desktopMotion, nil)
            let window = window(root, size: CGSize(width: width, height: 520), acceptsKeys: true)
            defer { window.orderOut(nil) }
            try await settle(window)
            let content = try XCTUnwrap(window.contentView)
            let editor = try XCTUnwrap(descendants(of: content).compactMap { $0 as? MessageEditor.Editor }.first)
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 4, length: 0))
            inspector.open(.sources)
            inspector.pages.maximized = width >= 720
            try await settle(window)
            XCTAssertFalse(editor.isEditable)
            XCTAssertNil(editor.send)
            XCTAssertFalse(window.firstResponder === editor)
            navigation.perform(.composer, store: store, prefs: prefs)
            try await settle(window, 0.3)
            XCTAssertEqual(inspector.pages.visible, width >= 720)
            XCTAssertFalse(inspector.pages.maximized)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertTrue(editor.isEditable)
            XCTAssertNotNil(editor.send)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
            XCTAssertEqual(store.draft, "keep this draft")
        }
    }

    func testRestoringManyTabsKeepsSelectedTabInView() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let store = DesktopStore()
        let navigation = InspectorNavigation()
        for index in 0..<14 {
            navigation.open(.file(PreviewFile(url: root.appendingPathComponent("Earlier-\(index).swift"))))
        }
        let file = root.appendingPathComponent("Final.swift")
        try Data("let done = true".utf8).write(to: file)
        navigation.open(.file(PreviewFile(url: file)))
        let view = ConversationInspector(navigation: navigation).environment(store).environment(prefs)
            .environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 360, height: 510))
        defer { window.orderOut(nil) }
        try await settle(window, 0.35)
        let labels = try visibleText(in: window, snapshot: "restored-tabs").filter { $0.1.y > 470 }.map(\.0)
        XCTAssertTrue(labels.contains { $0.contains("Final") }, "\(labels)")
    }
}
