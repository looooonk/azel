import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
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
