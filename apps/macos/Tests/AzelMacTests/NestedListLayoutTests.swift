import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testNestedListRowsHaveEvenSpacingInBothMessageRolesAndTheComposer() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        for markdown in ["- First\n  - Nested\n- Last", "1. First\n   1. Nested\n2. Last", "- First\n  1. Nested\n- Last"] {
            for user in [true, false] {
                let window = window(TranscriptMarkdown(text: markdown, cwd: "/tmp", preserveLineBreaks: user).environment(prefs))
                defer { window.orderOut(nil) }
                try await settle(window, 0.1)
                let rows = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? DocumentTextView }
                let points = try ["First", "Nested", "Last"].map { label in
                    let row = try XCTUnwrap(rows.first { $0.string == label })
                    return row.convert(CGPoint.zero, to: nil)
                }
                XCTAssertGreaterThan(points[1].x, points[0].x)
                XCTAssertEqual(points[0].y - points[1].y, points[1].y - points[2].y, accuracy: 1)
            }

            let editor = MessageEditor.Editor(frame: CGRect(x: 0, y: 0, width: 400, height: 180))
            editor.string = markdown
            editor.styleDraft(font: .systemFont(ofSize: 14), ink: .labelColor)
            let layout = try XCTUnwrap(editor.layoutManager)
            layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
            let heights = ["First", "Nested", "Last"].map {
                let glyph = layout.glyphIndexForCharacter(at: (markdown as NSString).range(of: $0).location)
                return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            }
            XCTAssertGreaterThan(heights[1], heights[0])
            XCTAssertEqual(heights[1] - heights[0], heights[2] - heights[1], accuracy: 0.5)
        }
    }
}
