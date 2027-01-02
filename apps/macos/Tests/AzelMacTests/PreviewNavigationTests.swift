import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testMarkdownLineLinkOpensTheRequestedSourceLineInANarrowPane() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("a long file name with spaces.md")
        let contents = (1...340).map { $0 == 263 ? "Exact destination" : "Other line \($0)" }.joined(separator: "\n")
        try contents.write(to: file, atomically: true, encoding: .utf8)
        let view = FilePreview(file: PreviewFile(url: file, line: 263), cwd: root.path)
            .environment(DesktopPreferences(directory: root)).popupHost().environment(DesktopNavigation())
        let window = window(view, size: CGSize(width: 324, height: 520))
        defer { window.orderOut(nil) }
        try await settle(window, 0.8)
        let host = try XCTUnwrap(window.contentView)
        let text = try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }
            .first { $0.string == "Exact destination" })
        XCTAssertFalse(text.visibleRect.isEmpty)
        XCTAssertEqual(text.convert(text.bounds, to: host).midY, host.bounds.midY, accuracy: 55)
        if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
            _ = try visibleText(in: window, snapshot: "narrow-markdown-line")
        }
    }

    func testLinkedFileVersionTracksAtomicSavesToItsDestination() throws {
        let folder = try directory()
        let source = folder.appendingPathComponent("input.txt")
        let link = folder.appendingPathComponent("link.txt")
        let manager = FileManager.default
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        try "First".write(to: source, atomically: true, encoding: .utf8)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        try manager.createSymbolicLink(at: link, withDestinationURL: source)
        let first = PreviewFileVersion(link)
        try "Other".write(to: source, atomically: true, encoding: .utf8)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        let changed = PreviewFileVersion(link)
        XCTAssertNotEqual(changed, first)
        XCTAssertEqual(changed, PreviewFileVersion(source))
        try manager.removeItem(at: source)
        XCTAssertNotEqual(PreviewFileVersion(link), changed)
    }

    func testFindReturnsEachMatchingLineOnceAcrossSparseAndDenseRanges() {
        var lines = Array(repeating: "Text", count: 1060)
        for i in [0, 1, 255, 256, 257, 515, 1024, 1059] { lines[i] = "🇨🇭 Café cafe\u{301} 😊" }
        for i in [2, 127, 254, 258, 514, 1023] { lines[i] = "" }
        for separator in ["\n", "\r", "\r\n", "\u{2028}"] {
            let document = PreviewSource(lines.joined(separator: separator), ext: "txt", dark: false)
            for query in ["CAFÉ", "cafe\u{301}", "🇨🇭", "😊", "text", "Z", separator, "t" + separator + "T"] {
                let expected = lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(query) }
                XCTAssertEqual(document.matchingLines(query), expected, query.debugDescription)
            }
        }
    }

    func testCRLFChangesKeepSeparateHunksAndNumberedRows() throws {
        let root = try directory()
        let file = PreviewFile(url: root.appendingPathComponent("crlf.txt"))
        _ = try WorkspaceChanges.git(root.path, ["init", "-q"])
        _ = try WorkspaceChanges.git(root.path, ["config", "core.autocrlf", "false"])
        try "first\r\nkeep\r\nlast\r\n".write(to: file.url, atomically: true, encoding: .utf8)
        _ = try WorkspaceChanges.git(root.path, ["add", "--", file.name])
        try "FIRST\r\nkeep\r\nLAST\r\n".write(to: file.url, atomically: true, encoding: .utf8)
        let diff = try PreviewDiff.load(file: file, scope: .unstaged, dark: false)
        XCTAssertEqual(diff.hunks.map(\.after), [0..<1, 2..<3])
        let patch = try WorkspaceChanges.git(root.path, ["diff", "--no-color", "--", file.name])
        let rows = PatchLines(patch, split: true).rows
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.last, .lines(old: .init(number: 3, text: "last"), new: .init(number: 3, text: "LAST"), changed: true))
    }
}

extension FilePreviewTests {
    func testDiffNavigationHandlesUnevenEditsAndEmptySides() {
        let source = PreviewSource("one\ntwo\nthree\nfour\nfive\nsix\n", ext: "txt", dark: false)
        let diff = PreviewDiff(before: source, after: source, hunks: [
            .init(before: 0..<0, after: 0..<2),
            .init(before: 1..<3, after: 3..<4),
            .init(before: 4..<5, after: 5..<5),
        ])
        for split in [true, false] {
            let rows = diff.rows(split: split)
            XCTAssertEqual(rows.compactMap(\.before), Array(0..<6))
            XCTAssertEqual(rows.compactMap(\.after), Array(0..<6))
            XCTAssertEqual(rows.map(\.id), Array(rows.indices))
            XCTAssertEqual(rows.destination(line: nil, hunk: 0), 0)
            XCTAssertEqual(rows.destination(line: nil, hunk: 1), 3)
            XCTAssertEqual(rows.destination(line: nil, hunk: 2), split ? 6 : 7)
            XCTAssertEqual(rows.destination(line: 3, hunk: nil), split ? 3 : 5)
            XCTAssertEqual(rows.destination(line: 5, hunk: nil), rows.count - 1)
            XCTAssertNil(rows.destination(line: 6, hunk: nil))
            XCTAssertNil(rows.destination(line: nil, hunk: 3))
        }
    }
}

extension FilePreviewTests {
    func testQuicklySwitchingPreviewColorsAndLanguagesKeepsSourceAndTheme() async throws {
        let text = "let favorite = \"🦊\"\n"
        func color(_ dark: Bool) throws -> NSColor {
            let lines = PreviewSource(text, ext: "swift", dark: dark).lines
            let styled = try XCTUnwrap(lines.styled)
            XCTAssertEqual(styled.string, text)
            return try XCTUnwrap(styled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        }
        let dark = try color(true)
        XCTAssertNil(PreviewSource(text, ext: "log", dark: true).lines.styled)
        let light = try color(false)
        XCTAssertNotEqual(dark, light)
        XCTAssertEqual(try color(true), dark)
        let samples = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for i in 0..<8 {
                group.addTask {
                    PreviewSource(text, ext: "swift", dark: i.isMultiple(of: 2)).lines.styled?.string
                }
            }
            var values: [String?] = []
            for await value in group { values.append(value) }
            return values
        }
        XCTAssertEqual(samples.compactMap { $0 }, Array(repeating: text, count: 8))
    }
}

extension FilePreviewTests {
    func visiblePreviewLine(_ text: String, in host: NSView, rightOf left: CGFloat = 0,
                            outside excluded: NSScrollView? = nil) -> DocumentTextView? {
        descendants(of: host).compactMap { $0 as? DocumentTextView }.first { row in
            guard row.string == text, !row.isHiddenOrHasHiddenAncestor,
                  row.enclosingScrollView !== excluded else { return false }
            // An unclipped SwiftUI row can report the entire viewport as its visibleRect.
            let visible = row.visibleRect.intersection(row.bounds)
            return !visible.isEmpty && row.convert(visible, to: host).midX > left
        }
    }

    /// The source can appear before its deferred line reveal completes.
    /// Wait for the row and its scroll position to survive a layout pass.
    @discardableResult
    func waitForPreviewLine(_ text: String, in window: NSWindow, rightOf left: CGFloat = 0,
                            outside excluded: NSScrollView? = nil,
                            file: StaticString = #filePath, line: UInt = #line) async throws -> NSScrollView {
        let host = try XCTUnwrap(window.contentView)
        let deadline = ContinuousClock.now + .seconds(4)
        var previous: NSScrollView?
        var bounds: CGRect?
        repeat {
            try await settle(window, 0.05)
            let row = visiblePreviewLine(text, in: host, rightOf: left, outside: excluded)
            let scroll = row?.enclosingScrollView
            if let scroll, scroll === previous, scroll.contentView.bounds == bounds { return scroll }
            previous = scroll
            bounds = scroll?.contentView.bounds
        } while ContinuousClock.now < deadline
        let shown = descendants(of: host).compactMap { $0 as? DocumentTextView }.filter { $0.visibleRect.intersects($0.bounds) }
        let lines = shown.prefix(30).map { "\($0.string.debugDescription) at \($0.convert($0.bounds, to: host))" }
        return try XCTUnwrap(nil, "Preview did not settle on \(text). Visible lines: \(lines)", file: file, line: line)
    }

    func testNarrowDiffNavigationOverridesOriginalLineLink() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("User Interface/Preview/Rendering/Components/Project Details/File Viewer/Fixtures")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Research summary for the development team.txt")
        _ = try WorkspaceChanges.git(root.path, ["init", "-q"])
        var lines = (1...400).map { "Row \($0)" }
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        _ = try WorkspaceChanges.git(root.path, ["add", "--", "."])
        lines[12] = "First revised paragraph"
        lines[320] = "Second revised paragraph"
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        struct Tab: View {
            let navigation: InspectorNavigation
            let cwd: String

            var body: some View {
                if case .file(let file) = navigation.pages.selection {
                    FilePreview(file: file, cwd: cwd, lineRequest: navigation.pages.lineRequest)
                }
            }
        }

        let navigation = InspectorNavigation()
        let link = InspectorTab.file(PreviewFile(url: file, line: 218))
        navigation.open(link)
        let view = Tab(navigation: navigation, cwd: root.path)
            .popupHost().environment(DesktopPreferences(directory: root)).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 324, height: 516), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)

        try await waitForPreviewLine("Row 218", in: window)
        try click(await renderedCenter("Show changes", in: window, snapshot: "narrow-deep-source"), in: window)
        try await waitForPreviewLine("First revised paragraph", in: window)
        _ = try await renderedCenter("development team.txt", in: window, snapshot: "narrow-deep-diff")
        // The 20 pt step buttons flank this counter. The scope picker
        // changes width with its title and the system font.
        let counter = try center("1/2", in: window)
        _ = try center("Unstaged", in: window)
        let open = try center("Open", in: window)
        XCTAssertLessThan(open.x + 66, host.bounds.width)
        try click(CGPoint(x: counter.x + 20, y: counter.y), in: window)
        try await waitForPreviewLine("Second revised paragraph", in: window)
        try click(CGPoint(x: open.x - 38, y: open.y), in: window)
        _ = try await renderedCenter("2/2", in: window, snapshot: "narrow-deep-split")
        try await waitForPreviewLine("Second revised paragraph", in: window)
        try click(CGPoint(x: counter.x - 20, y: counter.y), in: window)
        let diff = try await waitForPreviewLine("First revised paragraph", in: window)

        navigation.open(link)
        _ = try await renderedCenter("Show changes", in: window)
        // The diff can reveal the line too, and it stays on screen until
        // the file's source loads to replace it. Scroll the source's view,
        // which reveals the line again when it appears.
        let scroll = try await waitForPreviewLine("Row 218", in: window, outside: diff)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForPreviewLine("Row 1", in: window)
        navigation.open(link)
        try await waitForPreviewLine("Row 218", in: window)
        XCTAssertEqual(navigation.pages.tabs, [link])
    }
}
