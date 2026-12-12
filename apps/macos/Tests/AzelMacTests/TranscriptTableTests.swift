import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testWideTranscriptTableKeepsColumnsReadableInANarrowPane() async throws {
        let directory = try directory()
        let prefs = DesktopPreferences(directory: directory)
        prefs.textSize = 18
        let text = """
        Summary paragraph before the table.

        | Index | Project name | Changed files | Total time | Input tokens | Output tokens | Final verdict |
        | ---: | :--- | ---: | ---: | ---: | ---: | :---: |
        | 1 | `macOSApp.swift` | 210 | 3:12 | 17000 | 1042 | Passed |
        | 2 | Integration | 41 | 2:03 | 1200 | 320 | Failed |

        Text below the table.
        """
        let view = ScrollView { TranscriptMarkdown(text: text, cwd: directory.path).padding(12) }
            .environment(prefs)
        let window = window(view, size: CGSize(width: 348, height: 615))
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let host = try XCTUnwrap(window.contentView)
        let views = descendants(of: host).compactMap { $0 as? DocumentTextView }
        _ = try visibleText(in: window, snapshot: "table-narrow")
        let title = try XCTUnwrap(views.first { $0.string == "Project name" })
        let verdict = try XCTUnwrap(views.first { $0.string == "Passed" })
        let ending = try XCTUnwrap(views.first { $0.string == "Text below the table." })
        XCTAssertLessThan(title.bounds.height, 80)
        XCTAssertFalse(ending.visibleRect.isEmpty)
        let scroll = try XCTUnwrap(title.enclosingScrollView)
        let clip = scroll.contentView
        XCTAssertGreaterThan(scroll.documentView?.bounds.width ?? 0, clip.bounds.width)
        for text in views where text.enclosingScrollView === scroll {
            let frame = text.convert(text.bounds, to: clip)
            XCTAssertGreaterThanOrEqual(frame.minY, clip.bounds.minY - 1, text.string)
            XCTAssertLessThanOrEqual(frame.maxY, clip.bounds.maxY + 1, text.string)
        }
        let index = try XCTUnwrap(views.first { $0.string == "Index" })
        XCTAssertLessThan(index.convert(index.bounds, to: clip).minX, 30)
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 10_000, dy: 0)).origin)
        scroll.reflectScrolledClipView(clip)
        try await settle(window)
        XCTAssertFalse(verdict.visibleRect.isEmpty)
        XCTAssertFalse(ending.visibleRect.isEmpty)
        _ = try visibleText(in: window, snapshot: "table-narrow-end")
    }

    func testCompactCellsStayCenteredWithoutUnneededScrolling() async throws {
        let root = try directory()
        let table = "| A | B | C | D | E | F |\n|---|---|---|---|---|---|\n| 1 | 2 | 3 | 4 | 5 | 6 |"
        let view = TranscriptMarkdown(text: table, cwd: root.path).environment(DesktopPreferences(directory: root))
        let window = window(view, size: CGSize(width: 358, height: 160))
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let views = descendants(of: host).compactMap { $0 as? DocumentTextView }
        let first = try XCTUnwrap(views.first { $0.string == "A" })
        let last = try XCTUnwrap(views.first { $0.string == "F" })
        let left = first.convert(first.bounds, to: host).minX
        let right = last.convert(last.bounds, to: host).maxX
        _ = try visibleText(in: window, snapshot: "table-short")
        XCTAssertEqual(left + right, host.bounds.width, accuracy: 4)
        XCTAssertFalse(last.visibleRect.isEmpty)
        if let scroll = first.enclosingScrollView {
            XCTAssertLessThanOrEqual(scroll.documentView?.bounds.width ?? 0, scroll.contentView.bounds.width + 1)
        }
    }
}
