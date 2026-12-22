import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testRowSpacingIsNotTypesetAsACell() throws {
        let spaced = #"\begin{aligned}a&=b\\[4pt]c&=d\\[-.5em]e&=[0,1]\end{aligned}"#
        let plain = #"\begin{aligned}a&=b\\c&=d\\e&=[0,1]\end{aligned}"#
        XCTAssertEqual(FormulaGlyph.typesettingSource(spaced), plain)
        let intervals = #"\begin{matrix}[4pt]\\[a,b]\\[0,1]\end{matrix}"#
        XCTAssertEqual(FormulaGlyph.typesettingSource(intervals), intervals)
        let glyph = try XCTUnwrap(FormulaGlyph.render(spaced, size: 16, mode: .display))
        XCTAssertEqual(glyph.image.size, FormulaGlyph.render(plain, size: 16, mode: .display)?.image.size)
        XCTAssertEqual(glyph.image.accessibilityDescription, spaced)
    }

    func testQuotedAndStandaloneDisplaysRenderAndCopyAsTeX() async throws {
        let aligned = #"\boxed{\begin{aligned}x&=1\\[4pt]y&=2\end{aligned}}"#
        let array = #"\begin{array}{ccc}1&\cancel{2}&\boxed{3}\end{array}"#
        let matrix = #"\begin{pmatrix}a&b\\[6pt]c&d\end{pmatrix}"#
        let source = #"""
        > Given two values,
        > \[
        > \#(aligned)
        > \]
        > the sum is three.

        \[
        \#(array)
        \]

        A matrix
        \#(matrix)
        and its entries.
        """#
        let prefs = DesktopPreferences(directory: try directory())
        let window = window(TranscriptMarkdown(text: source, cwd: "/tmp").padding(16).environment(prefs),
                            size: CGSize(width: 480, height: 360))
        defer { window.orderOut(nil) }
        try await settle(window)
        let views = descendants(of: try XCTUnwrap(window.contentView))
        let copied = views.compactMap { ($0 as? DocumentTextView)?.textStorage }.compactMap { storage -> String? in
            guard storage.length == 1 else { return nil }
            return storage.attribute(.selectionReplacement, at: 0, effectiveRange: nil) as? String
        }
        XCTAssertEqual(copied.sorted(), [aligned, array, matrix].sorted())
        let png = try XCTUnwrap(try bitmap(in: window).representation(using: .png, properties: [:]))
        add(XCTAttachment(data: png, uniformTypeIdentifier: "public.png"))
        if let out = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            let directory = URL(fileURLWithPath: out, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("transcript-displays.png"))
        }
    }
}
