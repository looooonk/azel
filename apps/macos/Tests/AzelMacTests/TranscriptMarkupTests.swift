import XCTest
@testable import AzelMac

final class TranscriptMarkupTests: XCTestCase {
    func testPreservingBreaksAroundFormattedRunsKeepsLiteralCodeAndImageLinks() {
        for separator in ["\n", "\r", "\r\n"] {
            let prose = ["🥗 **bold**", "see [here](source.swift)", "*next*", "last"]
            let literal = ["", "~~~swift", "a", "b", "~~~", ""]
            let input = (prose + literal + ["![One](picture.png)", "tail", "end"]).joined(separator: separator)
            let markup = TranscriptMarkup(source: input, cwd: "/tmp", preserveLineBreaks: true)
            let output = (prose.dropLast().map { $0 + "  " } + ["last"] + literal
                + ["![One](<file:///tmp/picture.png>)  ", "tail  ", "end"]).joined(separator: separator)
            XCTAssertEqual(markup.source, output)
            XCTAssertEqual(markup.assets.map(\.title), ["One"])
        }
    }

    func testHardBreaksStayIntactAndConfiguredLineBreaksDoNotAffectTheAssistant() {
        let input = "first  \r\nsecond\\\nthird\rfourth\r\nfifth"
        let expected = "first  \r\nsecond\\\nthird  \rfourth  \r\nfifth"
        XCTAssertEqual(TranscriptMarkup(source: input, cwd: "/", preserveLineBreaks: true).source, expected)
        XCTAssertEqual(TranscriptMarkup(source: input, cwd: "/").source, input)

        let photo = "note\\\n![plot](p.png)\nend"
        let formatted = TranscriptMarkup(source: photo, cwd: "/tmp", preserveLineBreaks: true)
        XCTAssertEqual(formatted.source, "note\\\n![plot](<file:///tmp/p.png>)  \nend")
        let literal = "two\\\\\nlines"
        XCTAssertEqual(TranscriptMarkup(source: literal, cwd: "/", preserveLineBreaks: true).source, "two\\\\  \nlines")
    }

    func testSoftBreakMaskDoesNotLeakIntoAlternateImageText() throws {
        let text = "![Page\\\none](cover.png)\ncaption"
        let output = TranscriptMarkup(source: text, cwd: "/tmp", preserveLineBreaks: true)
        let title = try XCTUnwrap(output.assets.first?.title)
        XCTAssertEqual(title.split(whereSeparator: \.isWhitespace), ["Page", "one"])
    }

    func testTrailingSlashDoesNotTurnCodeIntoLinks() {
        let source = "~~~markdown\n~~~\\\n![not rendered](hidden.png)\n~~~\n\n![plot](plot.png)"
        let output = TranscriptMarkup(source: source, cwd: "/tmp", preserveLineBreaks: true)
        XCTAssertEqual(output.assets.map(\.title), ["plot"])
        XCTAssertTrue(output.source.contains("![not rendered](hidden.png)"))
    }

    func testImageSyntaxInDisplayMathDoesNotStealAnImageLabel() {
        let source = "$$ ![inside](cover.png) $$\n\nOutside\\\n![outside](cover.png)"
        let output = TranscriptMarkup(source: source, cwd: "/tmp")
        XCTAssertEqual(output.assets.map(\.title), ["outside"])
        XCTAssertEqual(output.equations.values.first, "![inside](cover.png)")
    }

    func testMarkupWithManyBreaks() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for count in [500, 1_000, 2_000, 4_000] {
            let lines = (0..<count).map { "Line \($0) ends in *emphasis*" }
            let text = lines.joined(separator: "\n")
            let start = ContinuousClock.now
            let markup = TranscriptMarkup(source: text, cwd: "/tmp", preserveLineBreaks: true)
            print("PERF prepare \(count) pasted lines in \(ContinuousClock.now - start)")
            XCTAssertEqual(markup.source, lines.joined(separator: "  \n"))
        }
    }
}
