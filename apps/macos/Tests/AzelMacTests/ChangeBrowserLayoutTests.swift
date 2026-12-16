import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testDiffGrowthHoldsTheReaderAfterTheDocumentResizesAndScrollsPartway() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let stack = ChangeReadingAnchor.Probe(frame: NSRect(x: 0, y: 0, width: 400, height: 1_050))
        scroll.documentView = stack
        let clip = scroll.contentView
        let loading = ChangeRow(path: "loading", isHeader: false)
        let reading = ChangeRow(path: "reading", isHeader: false)
        func frames(above height: CGFloat) -> [ChangeRow: CGRect] {
            [loading: CGRect(x: 0, y: 0, width: 400, height: height),
             reading: CGRect(x: 0, y: height + 20, width: 400, height: 900)]
        }
        stack.update(frames(above: 130), holding: false)
        stack.layoutSubtreeIfNeeded()
        clip.scroll(to: CGPoint(x: 0, y: 350))
        // The preferences arrive before the new document size. SwiftUI
        // then compensates for only part of the skeleton's growth.
        stack.update(frames(above: 780), holding: false)
        stack.setFrameSize(CGSize(width: 400, height: 1_700))
        clip.scroll(to: CGPoint(x: 0, y: 458))
        stack.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 1_000, accuracy: 0.5)
    }

    func testDiffGrowthHoldsTheReaderWhenTheStackIsPlacedBeforeTheDocumentGrows() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let stack = ChangeReadingAnchor.Probe(frame: NSRect(x: 0, y: 0, width: 400, height: 1_050))
        scroll.documentView = stack
        let clip = scroll.contentView
        let loading = ChangeRow(path: "loading", isHeader: false)
        let reading = ChangeRow(path: "reading", isHeader: false)
        func frames(above height: CGFloat) -> [ChangeRow: CGRect] {
            [loading: CGRect(x: 0, y: 0, width: 400, height: height),
             reading: CGRect(x: 0, y: height + 20, width: 400, height: 900)]
        }
        stack.update(frames(above: 130), holding: false)
        stack.layoutSubtreeIfNeeded()
        clip.scroll(to: CGPoint(x: 0, y: 350))
        // AppKit places the stack while the document is still its old
        // size, which stops the compensating scroll at the old end.
        stack.update(frames(above: 780), holding: false)
        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(CGSize(width: 400, height: 1_700))
        stack.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 1_000, accuracy: 0.5)
    }

    func testDiffGrowthInStagesKeepsTheAnchorWhenTheLazyStackDropsIt() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 656))
        let stack = ChangeReadingAnchor.Probe(frame: NSRect(x: 0, y: 0, width: 680, height: 4_000))
        scroll.documentView = stack
        let clip = scroll.contentView
        let loading = ChangeRow(path: "above", isHeader: false)
        let reading = ChangeRow(path: "current", isHeader: false)
        func place(above height: CGFloat, includesCurrent: Bool) {
            var frames = [loading: CGRect(x: 0, y: 800, width: 680, height: height)]
            if includesCurrent {
                frames[reading] = CGRect(x: 0, y: 800 + height + 32, width: 680, height: 752)
            }
            stack.update(frames, holding: false)
            stack.layoutSubtreeIfNeeded()
        }
        place(above: 136, includesCurrent: true)
        clip.scroll(to: CGPoint(x: 0, y: 820))
        // The first measurement can push the current file out of the
        // lazy stack's preferences before the last measurement arrives.
        place(above: 244, includesCurrent: false)
        XCTAssertEqual(clip.bounds.minY, 928, accuracy: 0.5)
        place(above: 752, includesCurrent: false)
        XCTAssertEqual(clip.bounds.minY, 1_436, accuracy: 0.5)
        place(above: 752, includesCurrent: true)
        XCTAssertEqual(clip.bounds.minY, 1_436, accuracy: 0.5)
    }

    func testDiffGrowthAcrossPartialMeasurementsKeepsTheNextFileInPlace() {
        let before = ChangeRow(path: "first", isHeader: false)
        let reading = ChangeRow(path: "second", isHeader: false)
        let files = [before, reading].map { WorkspaceFile(path: $0.path, added: 10, removed: 10, untracked: false) }
        let old = CGRect(x: 0, y: 968, width: 680, height: 752)
        let expanded = CGRect(x: 0, y: 800, width: 680, height: 752)
        let skeleton = CGRect(x: 0, y: 800, width: 680, height: 136)
        // The lazy list can publish a header by itself, omit the outgoing
        // file, or publish the incoming size before moving the old row.
        for partial in [[:], [before: skeleton], [reading: old], [before: expanded, reading: old]] {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 656))
            let stack = ChangeReadingAnchor.Probe(frame: NSRect(x: 0, y: 0, width: 680, height: 4_000))
            scroll.documentView = stack
            func place(_ frames: [ChangeRow: CGRect]) {
                stack.update(frames, holding: false, files: files)
                stack.layoutSubtreeIfNeeded()
            }
            place([reading: old])
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 820))
            place(partial)
            place([before: expanded])
            XCTAssertEqual(scroll.contentView.bounds.minY, 1_436, accuracy: 0.5, "partial rows \(partial)")
            place([before: expanded, reading: old.offsetBy(dx: 0, dy: 616)])
            XCTAssertEqual(scroll.contentView.bounds.minY, 1_436, accuracy: 0.5)
        }
    }

    func testReflowWithRowsBelowTheViewportDoesNotJumpToTheEnd() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let stack = LazyStackProbe(frame: NSRect(x: 0, y: 0, width: 400, height: 3_000))
        scroll.documentView = stack
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: 1_000))
        let start = clip.bounds
        let recovery = LazyStackRecovery()
        // A scroll towards the top can expose unplaced rows while only
        // the previous viewport's preferences are available.
        recovery.record([CGRect(x: 0, y: 1_500, width: 400, height: 300)])
        XCTAssertFalse(recovery.reveal(from: stack, in: scroll))
        XCTAssertEqual(clip.bounds, start)
    }

    func testScrollingUpThroughDiffsThatAreStillLoadingKeepsTheReadLinesInPlace() async throws {
        let root = try directory()
        let names = (0..<24).map { String(format: "file%02d.txt", $0) }
        func write(_ line: (Int, Int) -> String) throws {
            for (file, name) in names.enumerated() {
                try (0..<40).map { line(file, $0) }.joined(separator: "\n")
                    .write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }
        _ = try WorkspaceChanges.git(root.path, ["init", "-q", "-b", "main"])
        try write { _, line in "line \(line)" }
        _ = try WorkspaceChanges.git(root.path, ["add", "."])
        _ = try WorkspaceChanges.git(root.path, ["-c", "user.name=Test", "-c", "user.email=test@example.test",
                                                 "-c", "commit.gpgSign=false", "commit", "-qm", "base"])
        try write { file, line in line.isMultiple(of: 4) ? "changed line \(line) in file \(file)" : "line \(line)" }

        let window = window(ChangeBrowser(cwd: root.path).environment(DesktopStore()).popupHost(), size: CGSize(width: 700, height: 700))
        defer { window.orderOut(nil) }
        let model = ChangeBrowserModel.shared(for: root.path)
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while model.changes == nil && ContinuousClock.now < deadline { try await settle(window, 0.1) }
        try await settle(window, 0.5)
        let content = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSScrollView }.first)
        scroll.scrollerStyle = .legacy
        try await settle(window)
        let clip = scroll.contentView
        func scrollTo(_ y: CGFloat) {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            let target = CGRect(origin: CGPoint(x: 0, y: y), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        // The diffs above the end have not loaded, so scrolling back up reveals their skeletons.
        scrollTo(clip.documentRect.height - clip.bounds.height)
        try await settle(window, 0.8)

        func changedLines() -> [String: CGFloat] {
            let viewport = clip.convert(clip.bounds, to: nil)
            var result: [String: CGFloat] = [:]
            for case let text as DocumentTextView in descendants(of: content) {
                guard !text.isHiddenOrHasHiddenAncestor, !text.visibleRect.isEmpty, let layout = text.layoutManager, let container = text.textContainer else { continue }
                let string = text.string as NSString
                string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byLines) { line, range, _, _ in
                    guard let line, line.hasPrefix("changed line") else { return }
                    let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    let frame = text.convert(layout.boundingRect(forGlyphRange: glyphs, in: container), to: nil)
                    if viewport.contains(frame) { result[line] = frame.minY }
                }
            }
            return result
        }
        for step in 0..<4 {
            let before = changedLines()
            let start = clip.bounds.origin.y
            scrollTo(start - 250)
            // Window coordinates grow upward, so scrolling up moves the lines down by the same amount.
            let scrolled = clip.bounds.origin.y - start
            try await settle(window, 0.5)
            let after = changedLines()
            let kept = before.keys.filter { after[$0] != nil }
            XCTAssertFalse(kept.isEmpty, "step \(step) from \(start) by \(scrolled) to \(clip.bounds): \(before) became \(after)")
            for line in kept {
                XCTAssertEqual(try XCTUnwrap(after[line]) - (before[line] ?? 0), scrolled, accuracy: 1.5, "step \(step): \(line)")
            }
        }
    }

    func testDraggingTheScrollerPastALongDiffShowsTheFilesAfterIt() async throws {
        let root = try directory()
        let names = ["a-long.txt"] + (0..<12).map { String(format: "b%02d.txt", $0) }
        func write(_ line: (String, Int) -> String) throws {
            for name in names {
                try (0..<(name == names[0] ? 1500 : 3)).map { line(name, $0) }.joined(separator: "\n")
                    .write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }
        _ = try WorkspaceChanges.git(root.path, ["init", "-q", "-b", "main"])
        try write { _, line in "line \(line)" }
        _ = try WorkspaceChanges.git(root.path, ["add", "."])
        _ = try WorkspaceChanges.git(root.path, ["-c", "user.name=Test", "-c", "user.email=test@example.test",
                                                 "-c", "commit.gpgSign=false", "commit", "-qm", "base"])
        try write { name, line in "changed line \(line) of \(name)" }

        let window = window(ChangeBrowser(cwd: root.path).environment(DesktopStore()).popupHost(), size: CGSize(width: 700, height: 700))
        defer { window.orderOut(nil) }
        let model = ChangeBrowserModel.shared(for: root.path)
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while model.diffs[names[0]] == nil && ContinuousClock.now < deadline { try await settle(window, 0.1) }
        try await settle(window, 0.5)
        let content = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        // The long diff is all SwiftUI has measured, so it estimates the short ones after it far too tall, and
        // the knob reaches past their real end.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for fraction in [0.3, 0.6, 0.9, 1] {
            clip.scroll(to: CGPoint(x: 0, y: (clip.documentRect.height - clip.bounds.height) * fraction))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(window, 0.4)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window, 0.5)
        let viewport = clip.convert(clip.bounds, to: nil)
        let shown = descendants(of: content).compactMap { $0 as? DocumentTextView }
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: nil).intersects(viewport) }
        XCTAssertTrue(shown.contains { $0.string.hasPrefix("changed line 0 of \(names[names.count - 1])") },
                      "showing \(shown.map { $0.string.prefix(30) })")
    }

    func testChangedLinesHighlightTheCharactersThatDiffer() async throws {
        let patch = "@@ -1 +1 @@\n-let value = 1\n+let value = 2"
        let window = window(ScrollView { PatchPreview(patch: patch, split: true) })
        defer { window.orderOut(nil) }
        try await settle(window, 0.35)
        let texts = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? DocumentTextView }
        for side in ["let value = 1", "let value = 2"] {
            let storage = try XCTUnwrap(texts.first { $0.string == side }?.textStorage, side)
            XCTAssertNil(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil), side)
            var span = NSRange()
            XCTAssertTrue(storage.attribute(.backgroundColor, at: 12, effectiveRange: &span) is NSColor, side)
            XCTAssertEqual(span, NSRange(location: 12, length: 1), side)
        }
    }

    func testChangedRangesKeepEmojiAndCombiningMarksTogether() {
        let old = "cafe\u{301} 👩🏽‍💻 test"
        let new = "café 👨🏽‍💻 test"
        XCTAssertEqual(PatchSyntax.changedRange(in: old, comparedTo: new), (old as NSString).range(of: "👩🏽‍💻"))
        XCTAssertEqual(PatchSyntax.changedRange(in: new, comparedTo: old), (new as NSString).range(of: "👨🏽‍💻"))
        XCTAssertNil(PatchSyntax.changedRange(in: "ab", comparedTo: "aab"))
        XCTAssertEqual(PatchSyntax.changedRange(in: "aab", comparedTo: "ab"), NSRange(location: 1, length: 1))
    }

    func testPatchSyntaxUsesTheOffsetsOfTheOriginalCode() throws {
        let comment = "// 東京"
        let code = "let city = \"🗼\" // café"
        let syntax = PatchSyntax(patch: "@@ -1,2 +1,2 @@\n \(comment)\n-\(code)\n+\(code)", ext: "swift", dark: true)
        let lines = [comment, code].map { PatchBlock.Line(text: $0, syntax: syntax[$0]) }
        let block = PatchBlockView()
        block.update(.lines(lines), numberColumns: 1, minWidth: 0, palette: .init(EnvironmentValues()))
        let storage = try XCTUnwrap(block.text?.textStorage)
        XCTAssertEqual(storage.string, comment + "\n" + code)
        func color(of token: String) throws -> NSColor {
            let location = (storage.string as NSString).range(of: token).location
            return try XCTUnwrap(storage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor)
        }
        XCTAssertEqual(try color(of: "東京"), try color(of: "café"))
        XCTAssertNotEqual(try color(of: "let"), try color(of: "café"))
        XCTAssertNotEqual(try color(of: "🗼"), try color(of: "café"))
    }

    func testDiffBlocksMeasureTheirLinesAsTextKitLaysThemOut() throws {
        let palette = PatchBlockView.Palette(EnvironmentValues())
        for longest in ["    let value = compute(1, scale: 2) // a longer ASCII line", "    // 日本語のコメントと説明文を含む行", "    let emoji = \"🙂🙂🙂 → done\""] {
            let lines = ["func load() {", longest, "    return value", "}", ""].enumerated().map { index, text in
                PatchBlock.Line(first: index + 1, text: text)
            }
            let view = PatchBlockView()
            view.update(.lines(lines), numberColumns: 1, minWidth: 0, palette: palette)
            view.frame = CGRect(x: 0, y: 0, width: view.width, height: 200)
            view.layout()
            let text = try XCTUnwrap(view.text)
            let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
            manager.ensureLayout(for: container)
            var laidOut: CGFloat = 0
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
                laidOut = max(laidOut, ceil(used.width))
            }
            XCTAssertEqual(text.frame.width, laidOut, longest)
        }
    }
}
