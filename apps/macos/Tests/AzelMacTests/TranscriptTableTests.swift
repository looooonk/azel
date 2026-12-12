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

extension FilePreviewTests {
    func testWindowedTableStaysAlignedAndScrollableAtBothEdges() async throws {
        let directory = try directory()
        let prefs = DesktopPreferences(directory: directory)
        let head = "| Step | Application | Result | Verdict | Notes |\n|---:|:---|:---:|:---|:---|\n"
        let lines = (1...350).map { index in
            let name = index == 151 ? "A considerably longer application name" : "Desktop"
            return "| \(index) | \(name) | Done | Pass | Note \(index) |"
        }
        let text = head + lines.joined(separator: "\n")
        let view = MarkdownPreview(text: text, cwd: directory.path).environment(prefs)
        let window = window(view, size: CGSize(width: 370, height: 535))
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let host = try XCTUnwrap(window.contentView)
        func rows() -> [DocumentTextView] {
            descendants(of: host).compactMap { $0 as? DocumentTextView }
        }

        let step = try XCTUnwrap(rows().first { $0.string == "Step" })
        let start = try XCTUnwrap(rows().first { $0.string == "1" })
        let horizontal = try XCTUnwrap(step.enclosingScrollView)
        let vertical = try XCTUnwrap(horizontal.superview?.enclosingScrollView)
        vertical.scrollerStyle = .legacy
        horizontal.scrollerStyle = .legacy
        try await settle(window)
        let leading = start.convert(start.bounds, to: horizontal).maxX
        XCTAssertEqual(step.convert(step.bounds, to: horizontal).maxX, leading, accuracy: 2)
        XCTAssertLessThan(rows().count, 500)
        XCTAssertGreaterThan(horizontal.contentView.documentRect.width, horizontal.contentView.bounds.width)
        _ = try visibleText(in: window, snapshot: "long-table-start")
        let clip = vertical.contentView
        func jump(_ destination: CGFloat) async throws {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: vertical)
            let origin = CGPoint(x: 0, y: destination * (clip.documentRect.height - clip.bounds.height))
            clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
            vertical.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: vertical)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: vertical)
            let initial = clip.bounds.minY
            try await settle(window, 0.3)
            let expected = destination * (clip.documentRect.height - clip.bounds.height)
            XCTAssertEqual(clip.bounds.minY, expected, accuracy: clip.bounds.height / 2,
                           "Jumped to \(initial) before the table reflowed to \(clip.documentRect)")
        }
        for fraction in [0.35, 0.65, 1] {
            try await jump(fraction)
            let visible = rows().filter { $0.convert($0.bounds, to: host).intersects(host.bounds) && Int($0.string) != nil }
            XCTAssertFalse(visible.isEmpty)
            for item in visible {
                XCTAssertEqual(item.convert(item.bounds, to: horizontal).maxX, leading, accuracy: 2, item.string)
            }
            XCTAssertLessThan(rows().count, 650)
        }
        let right = horizontal.contentView
        right.scroll(to: right.constrainBoundsRect(right.bounds.offsetBy(dx: 1_000, dy: 0)).origin)
        horizontal.reflectScrolledClipView(right)
        try await settle(window)
        let last = try XCTUnwrap(rows().first { $0.string == "Note 350" })
        let frame = last.convert(last.bounds, to: host)
        XCTAssertTrue(frame.intersects(host.bounds),
                      "Last cell \(frame) at \(clip.bounds) of \(clip.documentRect), across \(right.bounds) of \(right.documentRect)")
        _ = try visibleText(in: window, snapshot: "long-table-end")
    }
}
