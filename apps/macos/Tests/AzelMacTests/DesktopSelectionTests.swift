import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class DesktopSelectionTests: XCTestCase {
    private func host(_ view: some View) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 540, height: 320),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view.frame(width: 540, height: 320, alignment: .topLeading))
        window.alphaValue = 0
        window.orderBack(nil)
        window.makeKey()
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func descendants<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        [root as? T].compactMap { $0 } + root.subviews.flatMap { descendants(type, in: $0) }
    }

    private func drag(in window: NSWindow, from start: CGPoint, to end: CGPoint) throws {
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let up = try event(.leftMouseUp, at: end)
        let drag = try event(.leftMouseDragged, at: end)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(drag, atStart: true)
        window.sendEvent(try event(.leftMouseDown, at: start))
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantPast,
                                          inMode: .default, dequeue: true) {
            window.sendEvent(next)
            if next.type == .leftMouseUp { break }
        }
    }

    /// Where `line` starts or ends in the window, whether it fills a text view or is one line of several.
    private func point(of line: String, atEnd: Bool, in views: [DocumentTextView]) throws -> CGPoint {
        if let view = views.first(where: { $0.string == line }) {
            return view.convert(CGPoint(x: atEnd ? view.bounds.maxX - 0.3 : 0.5, y: view.bounds.midY), to: nil)
        }
        let view = try XCTUnwrap(views.first { $0.string.components(separatedBy: "\n").contains(line) }, line)
        let lines = view.string.components(separatedBy: "\n")
        let offset = lines.prefix { $0 != line }.reduce(0) { $0 + ($1 as NSString).length + 1 }
        let layout = try XCTUnwrap(view.layoutManager)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: offset, length: (line as NSString).length), actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: try XCTUnwrap(view.textContainer))
        let origin = view.textContainerOrigin
        return view.convert(CGPoint(x: origin.x + (atEnd ? rect.maxX - 0.3 : rect.minX + 0.5), y: origin.y + rect.midY), to: nil)
    }

    private func dragText(_ window: NSWindow, first: String, last: String, reversed: Bool = false) throws -> String? {
        let views = descendants(DocumentTextView.self, in: try XCTUnwrap(window.contentView))
        let start = try point(of: first, atEnd: false, in: views)
        let end = try point(of: last, atEnd: true, in: views)
        try drag(in: window, from: reversed ? end : start, to: reversed ? start : end)
        let responder = try XCTUnwrap(window.firstResponder as? DocumentTextView)
        XCTAssertTrue(responder.validateMenuItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(responder.writeSelection(to: board, type: .string))
        return board.string(forType: .string)
    }

    func testDragAcrossHeadingListLinkAndCode() async throws {
        let markdown = "## Heading\n\n- Linked [word](https://example.com)\n- Second item\n\n```swift\na()\nb()\n```\n\nLast paragraph"
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let window = try await host(TranscriptMarkdown(text: markdown, cwd: "/tmp").environment(prefs))
        defer { window.orderOut(nil) }
        for backwards in [false, true] {
            let copied = try XCTUnwrap(dragText(window, first: "Heading", last: "Last paragraph", reversed: backwards))
            XCTAssertEqual(copied.components(separatedBy: .newlines).filter { !$0.isEmpty },
                           ["Heading", "Linked word", "Second item", "a()", "b()", "Last paragraph"])
        }
    }

    func testSelectionDrawsInTheActiveColorAcrossEveryParagraph() async throws {
        final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
        _ = NSApplication.shared
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let window = KeyWindow(contentRect: CGRect(x: -12000, y: 0, width: 540, height: 320), styleMask: .titled,
                               backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: TranscriptMarkdown(text: "First paragraph\n\nSecond paragraph", cwd: "/tmp")
            .environment(prefs).frame(width: 540, height: 320, alignment: .topLeading))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        _ = try dragText(window, first: "First paragraph", last: "Second paragraph")

        let colors = try ["First paragraph", "Second paragraph"].map { string in
            let view = try XCTUnwrap(descendants(DocumentTextView.self, in: try XCTUnwrap(window.contentView)).first { $0.string == string })
            let layout = try XCTUnwrap(view.layoutManager)
            let glyphs = layout.glyphRange(forCharacterRange: view.selectedRange(), actualCharacterRange: nil)
            let selected = layout.boundingRect(forGlyphRange: glyphs, in: try XCTUnwrap(view.textContainer))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
            // Glyphs leave the top edge of the line clear.
            return try XCTUnwrap(bitmap.colorAt(x: Int(selected.midX * scale), y: Int((selected.minY + 0.5) * scale))?.usingColorSpace(.sRGB))
        }
        XCTAssertGreaterThan(colors[0].alphaComponent, 0.5, "The first paragraph is selected.")
        for (first, second) in zip([colors[0].redComponent, colors[0].greenComponent, colors[0].blueComponent, colors[0].alphaComponent],
                                   [colors[1].redComponent, colors[1].greenComponent, colors[1].blueComponent, colors[1].alphaComponent]) {
            XCTAssertEqual(first, second, accuracy: 0.02, "\(colors)")
        }
    }

    func testSharedSelectionRedrawsWhenTheWindowChangesKeyStatus() async throws {
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let window = try await host(TranscriptMarkdown(text: "First paragraph\n\nSecond paragraph\n\nThird paragraph", cwd: "/tmp")
            .environment(prefs))
        defer { window.orderOut(nil) }
        _ = try dragText(window, first: "First paragraph", last: "Second paragraph")
        let views = descendants(DocumentTextView.self, in: try XCTUnwrap(window.contentView))
        let responder = try XCTUnwrap(window.firstResponder as? DocumentTextView)
        let sibling = try XCTUnwrap(views.first { $0 !== responder && $0.selectedRange().length > 0 })
        let unselected = try XCTUnwrap(views.first { $0.string == "Third paragraph" })
        // Text views draw into their layers, so only the layer records that it must draw again.
        func needsDisplay(_ view: NSView) throws -> Bool { try XCTUnwrap(view.layer).needsDisplay() }
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            for view in [sibling, unselected] { view.layer?.displayIfNeeded() }
            XCTAssertFalse(try needsDisplay(sibling))
            NotificationCenter.default.post(name: name, object: window)
            XCTAssertTrue(try needsDisplay(sibling), "\(name.rawValue)")
            XCTAssertFalse(try needsDisplay(unselected), "\(name.rawValue)")
        }
    }

    func testTableAndEquationStayInReadingOrderWhenCopied() async throws {
        let markdown = "First\n\n| A | B |\n|---|---|\n| α | β |\n\n$$x+y$$\n\nEnd"
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let window = try await host(TranscriptMarkdown(text: markdown, cwd: "/tmp").environment(prefs))
        defer { window.orderOut(nil) }
        let copied = try XCTUnwrap(dragText(window, first: "First", last: "End"))
        XCTAssertEqual(copied.split(whereSeparator: \.isWhitespace), ["First", "A", "B", "α", "β", "x+y", "End"])
    }

    func testSourceAndSplitDiffCopyAcrossLinesWithoutGutters() async throws {
        let before = PreviewSource("old one\nold two\nold three", ext: "txt", dark: true)
        let after = PreviewSource("new one\nnew two\nnew three", ext: "txt", dark: true)
        let diff = PreviewDiff(before: before, after: after, hunks: [.init(before: 0..<3, after: 0..<3)])
        for split in [false, true] {
            let window = try await host(PreviewCode(source: after, diff: split ? diff : nil, split: split, target: nil, hunk: nil))
            defer { window.orderOut(nil) }
            XCTAssertEqual(try dragText(window, first: "new one", last: "new three"), after.text)
            if split { XCTAssertEqual(try dragText(window, first: "old one", last: "old three", reversed: true), before.text) }
        }
    }

    func testDragsWithinEitherPatchColumn() async throws {
        let patch = "@@ -1,2 +1,2 @@\n-old first\n-old last\n+new first\n+new last"
        let window = try await host(PatchPreview(patch: patch, split: true))
        defer { window.orderOut(nil) }
        XCTAssertEqual(try dragText(window, first: "old first", last: "old last"), "old first\nold last")
        XCTAssertEqual(try dragText(window, first: "new first", last: "new last", reversed: true), "new first\nnew last")
    }

    func testDragsAcrossPatchBlocksCopyEveryLine() async throws {
        let removed = (0..<150).map { "-old \($0)" }, added = (0..<150).map { "+new \($0)" }
        let patch = "@@ -1,150 +1,150 @@\n" + (removed + added).joined(separator: "\n")
        for split in [true, false] {
            let window = try await host(ScrollView { PatchPreview(patch: patch, split: split) })
            defer { window.orderOut(nil) }
            let root = try XCTUnwrap(window.contentView)
            let deadline = ContinuousClock.now + .seconds(5)
            while descendants(DocumentTextView.self, in: root).isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                root.layoutSubtreeIfNeeded()
            }
            // Lines 98 and 103 sit in different blocks of a hundred rows.
            let scroll = try XCTUnwrap(descendants(NSScrollView.self, in: root).first { $0.hasVerticalScroller || $0.verticalScrollElasticity != .none })
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 95 * PatchBlock.rowHeight))
            scroll.reflectScrolledClipView(scroll.contentView)
            root.layoutSubtreeIfNeeded()
            let blocks = descendants(DocumentTextView.self, in: root).filter { $0.string.hasPrefix("old ") }
            XCTAssertGreaterThan(blocks.count, 1, "split: \(split)")
            let expected = (98...103).map { "old \($0)" }.joined(separator: "\n")
            XCTAssertEqual(try dragText(window, first: "old 98", last: "old 103"), expected, "split: \(split)")
            XCTAssertEqual(try dragText(window, first: "old 98", last: "old 103", reversed: true), expected, "split: \(split)")
        }
    }

    func testToolOutputScrollersOwnBothDragLanes() async throws {
        let output = Array(repeating: String(repeating: "word ", count: 80), count: 100).joined(separator: "\n")
        let window = try await host(ToolOutputText(value: output, label: "Tool output", maxHeight: 148))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        let pane = try XCTUnwrap(descendants(ToolOutputText.Pane.self, in: host).first)
        XCTAssertGreaterThan(pane.text.frame.width, pane.contentSize.width)
        XCTAssertGreaterThan(pane.text.frame.height, pane.contentSize.height)
        for scroller in [try XCTUnwrap(pane.verticalScroller), try XCTUnwrap(pane.horizontalScroller)] {
            let knob = scroller.rect(for: .knob)
            let start = scroller.convert(CGPoint(x: knob.midX, y: knob.midY), to: nil)
            let end = scroller.convert(CGPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
            let hit = host.hitTest(host.superview!.convert(start, from: nil))
            XCTAssertTrue(hit === scroller || hit?.isDescendant(of: scroller) == true, "Hit: \(String(describing: hit))")
            try drag(in: window, from: start, to: end)
            XCTAssertGreaterThan(scroller.doubleValue, 0)
            XCTAssertEqual(pane.text.selectedRange().length, 0)
        }
    }
}
