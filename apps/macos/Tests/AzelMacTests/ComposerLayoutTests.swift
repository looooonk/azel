import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testTypingANewLineGrowsTheComposerWithoutScrollingTheDraft() async throws {
        let window = window(GrowingEditor(), size: CGSize(width: 600, height: 500), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let editor = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? MessageEditor.Editor }.first)
        window.makeFirstResponder(editor)
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        editor.insertText("Line 1", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        for line in 2...6 {
            let height = clip.bounds.height
            editor.insertNewline(nil)
            editor.insertText("Line \(line)", replacementRange: NSRange(location: NSNotFound, length: 0))
            // The frame drawn right after the keystroke, before anything the run loop schedules for later.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertEqual(clip.bounds.minY, 0, accuracy: 0.5, "line \(line) scrolled the draft")
            XCTAssertGreaterThan(clip.bounds.height, height, "line \(line) did not grow the editor")
            try await settle(window)
        }
    }
}

/// The composer's editor at the height it reports, as the composer sizes it.
private struct GrowingEditor: View {
    @State private var text = ""
    @State private var height: CGFloat = 38

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
            MessageEditor(text: $text, height: $height, focusRequest: 1, sendKey: "Return", onSend: {})
                .frame(height: height).padding(20)
        }
    }
}
