import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testCompactListCanStartAndStopWindowingDuringAReply() async throws {
        let store = DesktopStore()
        var response = ChatMessage(id: "a", role: .assistant, text: "Result", title: "")
        store.messages = [response]
        let prefs = DesktopPreferences(directory: try directory())
        let view = TranscriptView().environment(store).environment(prefs)
        let window = window(view, size: CGSize(width: 650, height: 400))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func lines() -> [DocumentTextView] {
            descendants(of: host).compactMap { $0 as? DocumentTextView }
        }
        try await settle(window, 0.3)
        response.text = (1...125).map { "- Step \($0)" }.joined(separator: "\n")
        XCTAssertLessThan(response.text.utf8.count, TranscriptSegments.minimumLength)
        store.messages = [response]
        try await settle(window, 0.3)
        for width in [450, 680] {
            window.setContentSize(CGSize(width: width, height: 400))
            try await settle(window, 0.25)
            let visible = lines()
            XCTAssertLessThan(visible.count, 100)
            let last = try XCTUnwrap(visible.first { $0.string == "Step 125" })
            XCTAssertTrue(last.convert(last.bounds, to: host).intersects(host.bounds))
        }
        response.text = "Revised result"
        store.messages = [response]
        try await settle(window, 0.25)
        XCTAssertTrue(lines().contains { $0.string == response.text })
        XCTAssertFalse(lines().contains { $0.string.hasPrefix("Step ") })
    }

    func testWindowedListsAndParagraphsCopyEverySelectedLineAcrossAJump() async throws {
        for format in ["list", "paragraphs", "references"] {
            let count = 360
            let text = Self.markdownRows(count: count, format: format)
            let root = try directory()
            let prefs = DesktopPreferences(directory: root)
            let view = MarkdownPreview(text: text, cwd: root.path).environment(prefs)
            let window = window(view, size: CGSize(width: 670, height: 460))
            defer { window.orderOut(nil) }
            let host = try XCTUnwrap(window.contentView)
            func texts() -> [DocumentTextView] {
                descendants(of: host).compactMap { $0 as? DocumentTextView }
            }
            try await settle(window, 0.3)
            let first = try XCTUnwrap(texts().first { $0.string.hasPrefix("Requirement 1.") })
            let selection = try XCTUnwrap(first.selection)
            XCTAssertLessThan(texts().count, count / 2, format)
            let scroll = try XCTUnwrap(first.enclosingScrollView)
            selection.begin(at: .init(path: first.path, offset: 0))
            let clip = scroll.contentView
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: 1_000_000)).origin)
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.3)
            let last = try XCTUnwrap(texts().first { $0.string.hasPrefix("Requirement \(count).") }, format)
            XCTAssertTrue(last.convert(last.bounds, to: host).intersects(host.bounds), format)
            XCTAssertTrue(first.window === window)
            let end = last.convert(CGPoint(x: last.bounds.maxX - 0.5, y: last.bounds.midY), to: nil)
            selection.extend(to: end, in: window)
            try await settle(window, 0.25)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(selection.copy(to: board, rows: nil))
            let copied = try XCTUnwrap(board.string(forType: .string))
            let lines = copied.split(separator: "\n")
            XCTAssertEqual(lines.count, count, format)
            let expected = (1...count).map { "Requirement \($0). Check all results in Store.swift." }
            XCTAssertTrue(copied == expected.joined(separator: "\n"), "\(format): \(lines.first ?? "") to \(lines.last ?? "")")
            selection.clear()
            try await settle(window, 0.15)
            XCTAssertLessThan(texts().count, count / 2, format)
        }
    }
}

extension FilePreviewTests {
    func testWindowedFilesAndAnswersKeepReadingPositionWhenCrossingGroups() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let text = (1...460).map { index in
            "Passage \(index). " + String(repeating: "An *important* point about the next step. ", count: 1 + index % 4)
        }.joined(separator: "\n\n")
        for preview in [false, true] {
            let store = DesktopStore()
            store.messages = [ChatMessage(id: "a", role: .assistant, text: text, title: "Azel")]
            let view = Group {
                if preview { MarkdownPreview(text: text, cwd: "/tmp") }
                else { TranscriptView().environment(store) }
            }.environment(prefs)
            let window = window(view, size: CGSize(width: 450, height: 520))
            defer { window.orderOut(nil) }
            try await settle(window, 0.4)
            let host = try XCTUnwrap(window.contentView)
            let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
            let clip = scroll.contentView
            func visible() -> [(line: String, y: CGFloat)] {
                descendants(of: host).compactMap { view in
                    guard let view = view as? DocumentTextView, view.string.hasPrefix("Passage "),
                          !view.isHiddenOrHasHiddenAncestor else { return nil }
                    let frame = view.convert(view.bounds, to: host)
                    guard frame.intersects(host.bounds) else { return nil }
                    return (view.string, frame.midY)
                }
            }
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            clip.scroll(to: CGPoint(x: 0, y: clip.documentRect.height * 0.55))
            scroll.reflectScrolledClipView(clip)
            try await settle(window, 0.25)
            for index in 1...44 {
                let center = try XCTUnwrap(visible().min { abs($0.y - host.bounds.midY) < abs($1.y - host.bounds.midY) })
                let delta: CGFloat = index < 25 ? -110 : 110
                clip.scroll(to: clip.bounds.offsetBy(dx: 0, dy: delta).origin)
                scroll.reflectScrolledClipView(clip)
                try await settle(window, 0.025)
                let after = try XCTUnwrap(visible().first { $0.line == center.line }, "Step \(index) preview \(preview)")
                let expected = center.y + (host.isFlipped == clip.isFlipped ? -delta : delta)
                XCTAssertEqual(after.y, expected, accuracy: 2, "Step \(index) preview \(preview)")
            }
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window)
            XCTAssertFalse(visible().isEmpty)
            _ = try visibleText(in: window, snapshot: preview ? "markdown-mid-file" : "markdown-mid-reply")
        }
    }
}

extension FilePreviewTests {
    func testLongArticleKeepsWorkingFormulasAndReferencesAtBothEnds() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let source = Self.markdownRows(count: 361, format: "formulas")
        let document = MarkdownPreview(text: source, cwd: root.path).environment(prefs)
        let window = window(document, size: CGSize(width: 660, height: 510))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        try await settle(window, 0.4)

        for index in [1, 361] {
            let views = descendants(of: host).compactMap { $0 as? DocumentTextView }
            let row = try XCTUnwrap(views.first { $0.string.hasPrefix("Requirement \(index).") })
            let text = try XCTUnwrap(row.textStorage)
            let all = NSRange(location: 0, length: text.length)
            var links: [URL] = []
            var equations: [String] = []
            text.enumerateAttribute(.link, in: all) { value, _, _ in
                if let url = value as? URL { links.append(url) }
            }
            text.enumerateAttribute(.selectionReplacement, in: all) { value, _, _ in
                if let formula = value as? String, !formula.isEmpty { equations.append(formula) }
            }
            XCTAssertEqual(links, [root.appendingPathComponent("Guide.md")])
            XCTAssertEqual(equations, ["x^2"])
        }
        _ = try visibleText(in: window, snapshot: "math-references")
    }
}

extension FilePreviewTests {
    func testRecycledMarkdownRowsKeepTheirOwnLinksAndSelectionPaths() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        for format in ["list", "table", "paragraphs"] {
            let table = format == "table"
            let paragraphs = format == "paragraphs"
            let rows = (1...420).map { n in
                let link = "[Entry \(n)](https://example.com/row-\(n))"
                if paragraphs { return link }
                return table ? "| \(link) | Value \(n) |" : "- \(link)"
            }
            let text = (table ? "| Label | Value |\n| --- | --- |\n" : "") + rows.joined(separator: paragraphs ? "\n\n" : "\n")
            let window = window(MarkdownPreview(text: text, cwd: "/tmp").environment(prefs),
                                size: CGSize(width: 650, height: 420))
            defer { window.orderOut(nil) }
            try await settle(window, 0.3)
            let host = try XCTUnwrap(window.contentView)
            let probe = try XCTUnwrap(descendants(of: host).compactMap { $0 as? TranscriptScrollPosition.Probe }.first)
            let scroll = try XCTUnwrap(probe.enclosingScrollView)
            let clip = scroll.contentView
            func jump(_ fraction: CGFloat) async throws -> [DocumentTextView] {
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                clip.scroll(to: CGPoint(x: 0, y: clip.documentRect.height * fraction))
                scroll.reflectScrolledClipView(clip)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                try await settle(window, 0.3)
                return descendants(of: host).compactMap { $0 as? DocumentTextView }
                    .filter { $0.string.hasPrefix("Entry ") }
            }

            let first = try await jump(0.27)
            let original = Dictionary(uniqueKeysWithValues: first.map { (ObjectIdentifier($0), $0.string) })
            let second = try await jump(0.65)
            let recycled = second.filter { view in
                guard let old = original[ObjectIdentifier(view)] else { return false }
                return old != view.string
            }
            XCTAssertFalse(recycled.isEmpty, format)
            let paths = SegmentParser.segments(text).enumerated().flatMap { segment, source in
                source.components(separatedBy: "\n\n").indices.map { IndexPath(indexes: [segment, $0]) }
            }
            for view in recycled {
                let n = try XCTUnwrap(Int(view.string.dropFirst(6)))
                let target = try XCTUnwrap(view.textStorage?.attribute(.link, at: 0, effectiveRange: nil) as? URL)
                XCTAssertEqual(target.absoluteString, "https://example.com/row-\(n)")
                if paragraphs {
                    XCTAssertEqual(view.path, paths[n - 1])
                } else {
                    XCTAssertEqual(view.path.dropLast().last, table ? n : n - 1)
                }
                XCTAssertEqual(view.selectedRange().length, 0)
            }
        }
    }
}
