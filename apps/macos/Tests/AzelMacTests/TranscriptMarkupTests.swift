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

    func testStreamingImagesAndDisplayEquationsUseOriginalOffsetsAcrossEdits() {
        for separator in ["\n", "\r\n"] {
            let gap = separator + separator
            let example = ["~~~markdown", "", "$$literal$$", "![literal](ignored.png)", "~~~"].joined(separator: separator)
            let prose = String(repeating: "A long paragraph with **text**, [the report](report.pdf), and café." + gap, count: 26)
            let first = ["$$x_1$$", "![first](one.png)", prose, example, "\\[x_2\\]", "![second](two.png)", prose]
                .joined(separator: gap)
            let end = ["More words", "$$x_3$$", "![duplicate](one.png)", "![third](three.png)", "![later][plot]"]
                .joined(separator: gap)
            for source in [first + end, first + end + " more", first + end + gap + "[plot]: late.png",
                           first.replacingOccurrences(of: "x_1", with: "y") + end, (first + end).decomposedStringWithCanonicalMapping,
                           first + "$$a" + gap + "b$$" + gap + end] {
                let complete = TranscriptMarkup(source: source, cwd: "/tmp")
                let cached = TranscriptMarkup.cached(source, cwd: "/tmp", preserveLineBreaks: false, rendersFileCitations: true)
                XCTAssertTrue(cached.source.utf8.elementsEqual(complete.source.utf8))
                XCTAssertEqual(cached.equations, complete.equations)
                XCTAssertEqual(cached.assets, complete.assets)
            }
        }
    }

    func testIncrementalCitationsAgreeWithParsingCompleteReplies() {
        let reference = #":codex-file-citation{path="Docs/one.md" title="notes"}"#
        for separator in ["\n", "\r\n"] {
            let blank = separator + separator
            let prefix = String(repeating: "A long line of **text** with a file " + reference + blank, count: 24)
            let fence = ["```markdown", "", reference, "", "```"].joined(separator: separator)
            let text = prefix + fence + blank + prefix + "[" + reference + "][guide]" + blank
            for cwd in ["/tmp/first", "/tmp/second", "/tmp/first"] {
                for tail in ["continuing", "continuing" + blank + "[guide]: https://example.com",
                             "more " + reference, "> quoted " + reference + blank + "End"] {
                    let raw = text + tail
                    let complete = TranscriptFileCitations.replace(in: raw, cwd: cwd)
                    let streamed = TranscriptFileCitations.markdown(raw, cwd: cwd)
                    XCTAssertEqual(streamed, complete)
                    XCTAssertTrue(streamed.contains(fence))
                    XCTAssertTrue(streamed.contains("file://" + cwd + "/Docs/one.md"))
                }
            }
        }
    }

    func testCitationsInTheLastParagraphsFollowEditsAndNewReferenceDefinitions() {
        let reference = #":codex-file-citation{path="résumé.md" title="summary"}"#
        let gap = "\r\n\r\n"
        let short = ["See " + reference, "Example: `" + reference + "`", "[" + reference + "][guide]"]
            .joined(separator: gap)
        let long = String(repeating: "Earlier paragraph." + gap, count: 72)
        for prefix in ["", long] {
            for body in [short, short.replacingOccurrences(of: "résumé.md", with: "review.md")] {
                for tail in ["More", "More " + reference, "[guide]: https://example.com", "~~~\r\n" + reference] {
                    let source = prefix + body + gap + "Related notes" + gap + tail
                    let actual = TranscriptFileCitations.markdown(source, cwd: "/tmp")
                    let expected = TranscriptFileCitations.replace(in: source, cwd: "/tmp")
                    XCTAssertTrue(actual.utf8.elementsEqual(expected.utf8))
                }
            }
        }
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
