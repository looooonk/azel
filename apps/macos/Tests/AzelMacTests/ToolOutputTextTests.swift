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
            XCTAssertNil(ToolOutputText.Pane.size(of: sample, advance: 7, lineHeight: 13), sample.debugDescription)
            let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
            pane.updateDocument(sample)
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
