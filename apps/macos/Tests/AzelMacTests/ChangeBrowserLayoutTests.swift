import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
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
        let clip = scroll.contentView
        // The diffs above the end have not loaded, so scrolling back up reveals their skeletons.
        clip.scroll(to: CGPoint(x: 0, y: (scroll.documentView?.frame.height ?? 0) - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try await settle(window, 0.8)

        func changedLines() -> [String: CGFloat] {
            let viewport = clip.convert(clip.bounds, to: nil)
            var result: [String: CGFloat] = [:]
            for case let text as DocumentTextView in descendants(of: content) {
                guard let layout = text.layoutManager, let container = text.textContainer else { continue }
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
            clip.scroll(to: CGPoint(x: 0, y: start - 250))
            scroll.reflectScrolledClipView(clip)
            // Window coordinates grow upward, so scrolling up moves the lines down by the same amount.
            let scrolled = clip.bounds.origin.y - start
            try await settle(window, 0.5)
            let after = changedLines()
            let kept = before.keys.filter { after[$0] != nil }
            XCTAssertFalse(kept.isEmpty, "step \(step): none of \(before.keys.sorted()) stayed in view")
            for line in kept {
                XCTAssertEqual(try XCTUnwrap(after[line]) - (before[line] ?? 0), scrolled, accuracy: 1.5, "step \(step): \(line)")
            }
        }
    }
}
