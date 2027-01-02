import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testFileFindReturnsToMarkdownAndRestoresTheChosenModeOnEscape() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("Guide.md")
        try "# Chapter\n\n**Search target**\n".write(to: file, atomically: true, encoding: .utf8)
        let view = FilePreview(file: PreviewFile(url: file), cwd: root.path)
            .environment(DesktopPreferences(directory: root)).popupHost().workspaceEscapeHost()
        let window = window(view, size: CGSize(width: 324, height: 516), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func inSource() -> Bool {
            descendants(of: host).contains { ($0 as? DocumentTextView)?.string == "# Chapter" && !$0.visibleRect.isEmpty }
        }
        func find() async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            try await settle(window)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText("target", replacementRange: editor.selectedRange())
            try await settle(window)
            XCTAssertTrue(inSource())
        }
        _ = try await renderedCenter("View source", in: window)
        XCTAssertFalse(inSource())
        try await find()
        XCTAssertFalse(try visibleText(in: window, snapshot: "find-markdown", matching: "Preview").isEmpty)
        XCTAssertTrue(try visibleText(in: window, matching: "Button").isEmpty)
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)
        XCTAssertFalse(inSource())
        try click(center("View source", in: window), in: window)
        try await settle(window)
        XCTAssertTrue(inSource())
        try await find()
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)
        XCTAssertTrue(inSource())
        XCTAssertFalse(window.firstResponder is NSTextView)
        try await find()
        try click(center("Preview", in: window), in: window)
        try await settle(window)
        XCTAssertFalse(inSource())
        XCTAssertFalse(window.firstResponder is NSTextView)
    }

    func testFileBrowserKeepsTextReadableInNarrowAndWidePanes() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("Guide.txt")
        try "Example paragraph".write(to: file, atomically: true, encoding: .utf8)
        let second = root.appendingPathComponent("Article.txt")
        try "Second".write(to: second, atomically: true, encoding: .utf8)
        for width in [324, 760] {
            var selected: URL?
            let view = FilePreview(file: PreviewFile(url: file), cwd: root.path)
                .environment(DesktopPreferences(directory: root)).environment(\.openTranscriptFile, { selected = $0.url })
                .popupHost().workspaceEscapeHost()
            let window = window(view, size: CGSize(width: width, height: 450), acceptsKeys: true)
            defer { window.orderOut(nil) }
            let open = try await renderedCenter("Open", in: window, snapshot: "files-closed-\(width)")
            // Aim at the middle of the folder icon after the 22 pt menu arrow.
            // The trailing edge can fall outside the button when OCR includes the arrow.
            let button = CGPoint(x: open.x + 52, y: open.y)
            try click(button, in: window)
            _ = try await renderedCenter("Article.txt", in: window, snapshot: "files-\(width)")
            let row = try XCTUnwrap(descendants(of: XCTUnwrap(window.contentView)).first {
                ($0 as? DocumentTextView)?.string == "Example paragraph"
            })
            let scroll = try XCTUnwrap(row.enclosingScrollView)
            XCTAssertGreaterThanOrEqual(scroll.bounds.width, 320)
            if width == 324 {
                try sendKey(53, "\u{1b}", to: window)
                try await settle(window)
                XCTAssertTrue(try visibleText(in: window, matching: "Article.txt").isEmpty)
                try click(button, in: window)
            } else {
                XCTAssertLessThan(scroll.bounds.width, 610)
            }
            try click(await renderedCenter("Article.txt", in: window), in: window)
            XCTAssertEqual(selected?.path, second.path)
            try await settle(window)
            XCTAssertEqual(try visibleText(in: window, matching: "Article.txt").isEmpty, width == 324)
        }
    }
}
