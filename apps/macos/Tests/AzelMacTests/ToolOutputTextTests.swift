import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ToolOutputTextTests: XCTestCase {
    /// The pane counts the size of plain output instead of laying all of it out, which took 440 ms for 4 MB.
    func testCountedSizeMatchesTheLaidOutSize() throws {
        let samples = [
            "one line", "two\nlines", "ends with a newline\n", "\n\nleading blank lines", "trailing spaces   \nnext",
            "tab\there\tand\tthere", "\tindented\n\t\tdeeper\n", "crlf\r\nline two\r\nthree", "lone\rreturn", "x",
            String(repeating: "wide ", count: 60) + "\nshort", (0..<300).map { "line \($0) with some text" }.joined(separator: "\n"),
        ]
        for sample in samples {
            let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
            pane.updateDocument(sample)
            XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane), sample.debugDescription)
        }
    }

    /// Text the count can't measure, as from another font or past the last tab stop, lays out to size it.
    func testOutputTheCountCannotMeasureLaysOut() throws {
        for sample in ["名前\nwidth\n", "emoji 🙂 line", "a\tb\tc\td\te\tf\tg\th\ti\tj\tk\tl\tm\tn\to", "bell\u{7}"] {
            let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
            pane.updateDocument(sample)
            XCTAssertNil(pane.text.lines, sample.debugDescription)
            XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane), sample.debugDescription)
        }
    }

    /// The empty line after a final line break spanned the unbounded container, which scrolled 10 million points.
    func testAFinalLineBreakAddsALineButNoWidth() {
        for sample in ["ends with a newline\n", "名前 ends with a newline\n"] {
            let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
            pane.updateDocument(sample)
            XCTAssertLessThan(pane.text.frame.width, 300, sample.debugDescription)
            XCTAssertEqual(pane.text.frame.height, 26, accuracy: 1, sample.debugDescription)
        }
    }

    /// The lines lay out at the places the counted size leaves for them.
    func testTheEndOfALongOutputDrawsAtTheBottomOfItsSize() throws {
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 800, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.orderBack(nil)
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
        window.contentView?.addSubview(pane)
        let output = (0..<40_000).map { "build step \($0) finished" }.joined(separator: "\n")
        pane.updateDocument(output)
        pane.display()
        let manager = try XCTUnwrap(pane.text.layoutManager)
        XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), (output as NSString).length, "Laid out every line to draw the first")
        pane.contentView.scroll(to: CGPoint(x: 0, y: pane.text.frame.height - pane.contentSize.height))
        pane.reflectScrolledClipView(pane.contentView)
        pane.display()
        let last = manager.glyphIndexForCharacter(at: (output as NSString).length - 1)
        let line = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
        XCTAssertEqual(line.maxY, pane.text.frame.height, accuracy: 0.5)
    }

    private func laidOutSize(in pane: ToolOutputText.Pane) throws -> CGSize {
        ToolOutputText.Pane.laidOutSize(try XCTUnwrap(pane.text.layoutManager), try XCTUnwrap(pane.text.textContainer))
    }
}

extension ToolOutputTextTests {
    func testLargeOutputDrawsTheSameLinesAsNativeLayoutWithoutLayingOutThePrefix() throws {
        let endings = ["\r\n", "\n", "\r", "\n"]
        let output = (0..<4_000).map { "step \($0)\tfinished " + String(repeating: ".", count: $0 % 85) + endings[$0 % 4] }.joined()
        try assertMatchesNative(output)
    }

    func testLogWithUnicodeMatchesNativeLayoutAcrossVisibleSlices() throws {
        let regular = (0..<4_000).map { "└─ Step \($0) → ✓ done — café \t ΑΒΓ" }.joined(separator: "\n")
        try assertMatchesNative(regular)
        let mixed = (0..<4_000).map {
            if $0.isMultiple(of: 9) { return "🐱 コンパイル 名前 📊 e\u{301} 👩🏿‍💻 \($0)\r\n" }
            return "Step \($0) with some more output goes here\n"
        }.joined()
        try assertMatchesNative(mixed)
    }

    func testWideLogMatchesNativeLayoutAcrossColumnAndRowBoundaries() throws {
        let wide = (0..<6200).map { "id=\($0) ;" }.joined()
        let mixed = (0..<19).map { "line \($0)\ttext" }.joined(separator: "\r\n")
        let output = "first\n" + wide + "\r\n" + mixed + "\n" + wide + "\nlast\n" + wide
        try assertMatchesNative(output, columns: true)
    }

    func testWideLogKeepsTheOriginalTextForSelectionAsItGrows() throws {
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 310, height: 148))
        let window = NSWindow(contentRect: NSRect(x: -12000, y: 0, width: 380, height: 200),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView?.addSubview(pane)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let record = String(repeating: "abcdefghij", count: 8200)
        let area = CGRect(x: 115_000, y: 0, width: 308, height: 130)
        var output = record
        for suffix in ["", " tail\r", "\n" + record, "\n" + record] {
            output += suffix
            pane.updateDocument(output)
            let lines = try XCTUnwrap(pane.text.lines)
            var units = 0
            lines.draw(in: area) { units += $0.range.length }
            XCTAssertGreaterThan(units, 30)
            XCTAssertLessThan(units, 256)
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let range = NSRange(location: record.utf16.count - 8, length: 25)
        XCTAssertTrue(window.makeFirstResponder(pane.text))
        pane.text.setSelectedRange(range)
        XCTAssertTrue(pane.text.writeSelection(to: board, types: pane.text.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), (output as NSString).substring(with: range))
        pane.updateDocument(output + "\nMore")
        XCTAssertEqual(pane.text.selectedRange(), range)
    }

    private func assertMatchesNative(_ output: String, columns: Bool = false) throws {
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 800, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.alphaValue = 0
        window.orderBack(nil)
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 312, height: 148))
        window.contentView?.addSubview(pane)
        pane.updateDocument(output)
        pane.text.textColor = .systemBlue
        let manager = try XCTUnwrap(pane.text.layoutManager)
        var positions = [CGPoint(x: 0, y: pane.text.frame.height - pane.contentSize.height),
                         CGPoint(x: 9, y: 14_196.5), CGPoint(x: 22, y: 19.5), .zero]
        if columns {
            let end = pane.text.frame.width - pane.contentSize.width
            positions = [.zero, CGPoint(x: 256, y: 19.5), CGPoint(x: end, y: 0),
                         CGPoint(x: end / 3, y: 15.5), CGPoint(x: 1_120, y: 172), CGPoint(x: end, y: 172)]
        }
        func image(at position: CGPoint) throws -> Data {
            pane.contentView.scroll(to: position)
            pane.reflectScrolledClipView(pane.contentView)
            let rect = pane.text.visibleRect
            let bitmap = try XCTUnwrap(pane.text.bitmapImageRepForCachingDisplay(in: rect))
            pane.text.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        XCTAssertNotNil(pane.text.lines)
        let fast = try positions.map(image)
        XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), 20_000)
        pane.text.lines = nil
        XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
        for (position, expected) in zip(positions, fast) {
            XCTAssertEqual(try image(at: position), expected, "Scrolled to \(position)")
        }
    }

    func testAppendingPreservesSelectionAndPositionAcrossCRLFAndUnicodeFallback() throws {
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 310, height: 148))
        var output = String(repeating: "some output\n", count: 6_007) + "seven\r"
        pane.updateDocument(output)
        pane.contentView.scroll(to: CGPoint(x: 0, y: 6720))
        let selection = NSRange(location: 6_240, length: 11)
        pane.text.setSelectedRange(selection)
        let origin = pane.contentView.bounds.origin
        for suffix in ["\nNext", " line\n", "now 🐱", " and another\n", "שלום"] {
            output += suffix
            pane.updateDocument(output)
            XCTAssertEqual(pane.text.string, output)
            XCTAssertEqual(pane.text.selectedRange(), selection)
            XCTAssertEqual(pane.contentView.bounds.origin, origin)
            XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
        }
        XCTAssertNil(pane.text.lines)
        pane.updateDocument("complete replacement")
        XCTAssertEqual(pane.text.string, "complete replacement")
        XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
    }
}

extension ToolOutputTextTests {
    func testLeadingEmojiDoNotChangeTheFontOfAppendedOrReplacementText() throws {
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 312, height: 148))
        let logFont = try XCTUnwrap(pane.text.font)
        for output in ["🐱\n", "🐱\nnew text", "replacement"] {
            pane.updateDocument(output)
            let actualSize = try laidOutSize(in: pane)
            let storage = try XCTUnwrap(pane.text.textStorage)
            if output.hasSuffix("t") {
                let font = storage.attribute(.font, at: storage.length - 1, effectiveRange: nil) as? NSFont
                XCTAssertEqual(font, logFont)
                XCTAssertEqual(pane.text.frame.size, actualSize)
            }
        }
    }
}

extension ToolOutputTextTests {
    func testAppendKeepsUnicodeSpellingAndMeasuresTheWholeLastLine() throws {
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 310, height: 148))
        let prefix = String(repeating: "some output\n", count: 6_007)
        for last in ["Caf\u{e9}", "Cafe\u{301}", "Cafe\u{301} 🐱", "Cafe\u{301} 🐱\tファイル", "Cafe\u{301} 🐱\tファイル\r\nend"] {
            let output = prefix + last
            pane.updateDocument(output)
            XCTAssertTrue(pane.text.string.utf8.elementsEqual(output.utf8))
            XCTAssertNotNil(pane.text.lines)
            XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
        }
    }
}

extension ToolOutputTextTests {
    func testGrowingPastSliceThresholdRechecksEarlyNonASCIIAndKeepsCRLFAcrossBuffers() throws {
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 310, height: 148))
        pane.updateDocument("🐱\n")
        XCTAssertNil(pane.text.lines)
        let block = "🐱\n" + String(repeating: ".", count: 16_380) + "\r\n"
        let output = String(repeating: block, count: 5) + String(repeating: "regular output\n", count: 3_000)
        pane.updateDocument(output)
        XCTAssertNotNil(pane.text.lines)
        XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
        pane.updateDocument(output + "\nemoji 🐱\u{2028}end")
        XCTAssertNil(pane.text.lines)
        XCTAssertEqual(pane.text.frame.size, try laidOutSize(in: pane))
    }
}
