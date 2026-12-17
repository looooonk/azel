import Markdown
import XCTest
@testable import AzelMac

final class TranscriptSegmentsTests: XCTestCase {
    private func paragraph(_ index: Int) -> String {
        "Paragraph \(index) explains one more part of the change in enough words to fill a line or two of the reply."
    }

    /// The top-level blocks of `source`, rendered back to normalized Markdown.
    private func blocks(_ source: some StringProtocol) -> [String] {
        Document(parsing: String(source)).children.map { $0.format().trimmingCharacters(in: .newlines) }
    }

    private func assertParsesTheSame(_ source: String, minimumLength: Int = 40,
                                     file: StaticString = #filePath, line: UInt = #line) -> [Substring] {
        let segments = TranscriptSegments.split(source, minimumLength: minimumLength)
        XCTAssertEqual(segments.flatMap(blocks), blocks(source), file: file, line: line)
        return segments
    }

    func testShortMessagesStayWhole() {
        XCTAssertEqual(TranscriptSegments.split("One\n\nTwo"), ["One\n\nTwo"])
        XCTAssertEqual(TranscriptSegments.split(""), [""])
    }

    func testLongRepliesSplitBetweenTopLevelBlocks() {
        let source = (0..<12).map(paragraph).joined(separator: "\n\n")
        let segments = assertParsesTheSame(source, minimumLength: 200)
        XCTAssertGreaterThan(segments.count, 3)
        XCTAssertTrue(segments.dropLast().allSatisfy { $0.utf8.count >= 200 && !$0.hasSuffix("\n") })
    }

    func testWindowsLineBreaksAndNonASCIITextSplitOnCharacterBoundaries() {
        let source = (0..<12).map { "Absatz \($0) erklärt die Änderung 🙂 in einigen Wörtern." }.joined(separator: "\r\n\r\n")
        let segments = assertParsesTheSame(source, minimumLength: 100)
        XCTAssertGreaterThan(segments.count, 2)
        XCTAssertTrue(segments.allSatisfy { $0.hasPrefix("Absatz") && !$0.hasSuffix("\r") })
    }

    func testSplitsStayPutWhileAReplyStreams() {
        let source = (0..<12).map(paragraph).joined(separator: "\n\n")
        let final = TranscriptSegments.split(source, minimumLength: 200)
        for length in stride(from: 1, through: source.count, by: 7) {
            let partial = TranscriptSegments.split(String(source.prefix(length)), minimumLength: 200)
            XCTAssertEqual(Array(partial.dropLast()), Array(final.prefix(partial.count - 1)))
        }
    }

    func testFencesListsAndQuotesKeepTheirBlankLines() {
        let source = """
        Intro paragraph that is long enough to end a segment.

        ```swift
        let first = 1

        Not a paragraph, still code.

        ```

        - A list item

          A continuation paragraph of the same item.

        - Another item

        1. Ordered

        2. Still the same list

        > A quote

        > Another quote right after

        Closing paragraph.

            indented code

        Final words.
        """
        let segments = assertParsesTheSame(source, minimumLength: 1)
        XCTAssertEqual(segments.first, "Intro paragraph that is long enough to end a segment.")
        XCTAssertFalse(segments.contains { $0.hasPrefix("Not a paragraph") || $0.hasPrefix("2.") || $0.hasPrefix("A continuation") })
        XCTAssertTrue(segments.contains { $0.hasPrefix("Closing paragraph.") })
    }

    func testConstructsThatReachAcrossBlankLinesKeepTheMessageWhole() {
        let filler = (0..<8).map(paragraph).joined(separator: "\n\n")
        for construct in ["[guide]: https://example.com", "$$\nx\n\ny\n$$", "\\[\nx\n\\]", "<pre>\na\n\nb\n</pre>",
                          "<!--\nnote\n\nmore\n-->", "<PRE>\na\n\nb\n</PRE>", "[^1]: A footnote."] {
            let source = "See [the guide][guide].\n\n" + filler + "\n\n" + construct
            XCTAssertEqual(TranscriptSegments.split(source, minimumLength: 40).count, 1, construct)
        }
    }

    func testIndentedFencesThatAContainerMayEndStopSplitting() {
        let source = """
        A first paragraph that is long enough to end a segment.

        Steps:
        - Item
          ```

          code

        Text that closes the item and its fence.

        ```
        code again

        Not a heading
        ```

        After.
        """
        let segments = assertParsesTheSame(source, minimumLength: 1)
        XCTAssertEqual(segments.last?.hasPrefix("Steps:"), true)
    }

    func testIndentedFencesInsideListsStillAllowLaterSplits() {
        let source = """
        1. Run this:
           ```bash

           make
           ```

        Then read the output, which is long enough to end a segment.

        Done.
        """
        // The unterminated last line may still grow, so it never starts a segment.
        let segments = assertParsesTheSame(source, minimumLength: 1)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments.last?.hasPrefix("Then read"), true)
    }

    func testPartitioningAgainKeepsTheStorageOfUnchangedTurns() {
        var items = [
            ChatMessage(id: "u1", role: .user, text: "Rename the file.", title: "You"),
            ChatMessage(id: "a1", role: .assistant, text: "Renamed it.", title: "Azel"),
            ChatMessage(id: "end1", role: .separator, text: "Took 3s", title: ""),
            ChatMessage(id: "u2", role: .user, text: "Now test it.", title: "You"),
            ChatMessage(id: "a2", role: .assistant, text: "Running", title: "Azel"),
        ]
        let before = TranscriptTurn.partition(items)
        items[items.count - 1].text += " the tests"
        let after = TranscriptTurn.partition(items, reusing: before)
        XCTAssertEqual(after, TranscriptTurn.partition(items))
        func storage(_ turn: TranscriptTurn) -> UnsafePointer<ChatMessage>? { turn.messages.withUnsafeBufferPointer(\.baseAddress) }
        XCTAssertEqual(storage(after[0]), storage(before[0]))
        XCTAssertNotEqual(storage(after[1]), storage(before[1]))
        XCTAssertEqual(after[1].messages.last?.text, "Running the tests")
    }

    func testPartitioningAgainKeepsFinishedTurnsAndSplitsTheSameAsAfresh() {
        func turn(_ index: Int, steps: Int) -> [ChatMessage] {
            var items = [ChatMessage(id: "u\(index)", role: .user, text: "Task \(index)", title: "You")]
            for step in 0..<steps {
                for call in 0..<3 {
                    items.append(ChatMessage(id: "t\(index)-\(step)-\(call)", role: .tool, text: "", title: "rg", toolKind: .command))
                }
                items.append(ChatMessage(id: "a\(index)-\(step)", role: .assistant, text: "Step \(step).", title: "Azel"))
            }
            return items
        }
        func end(_ index: Int, _ text: String = "Interrupted") -> ChatMessage {
            ChatMessage(id: "end\(index)", role: .separator, text: text, title: "")
        }
        // Interrupted turns split into runs, and finished ones fold whole.
        var chat = turn(0, steps: 30)
        chat.append(end(0))
        chat += turn(1, steps: 2)
        chat.append(end(1, "Took 4s"))
        chat += turn(2, steps: 30)
        chat.append(end(2))
        chat += turn(3, steps: 5)
        let before = TranscriptTurn.partition(chat, splittingAtRequests: true)
        func storage(_ turn: TranscriptTurn) -> UnsafePointer<ChatMessage>? { turn.messages.withUnsafeBufferPointer(\.baseAddress) }
        func assertSplitsAfresh(_ items: [ChatMessage], keeping kept: Int, line: UInt = #line) {
            let after = TranscriptTurn.partition(items, splittingAtRequests: true, reusing: before)
            XCTAssertEqual(after, TranscriptTurn.partition(items, splittingAtRequests: true), line: line)
            for index in 0..<kept { XCTAssertEqual(storage(after[index]), storage(before[index]), line: line) }
        }
        let firstTurn = before.firstIndex { $0.ending?.id == "end0" }! + 1
        let finishedTurns = before.firstIndex { $0.ending?.id == "end2" }! + 1

        var streamed = chat
        streamed[streamed.count - 1].text += " More detail."
        assertSplitsAfresh(streamed, keeping: finishedTurns)
        assertSplitsAfresh(chat + [end(3)] + turn(4, steps: 1), keeping: finishedTurns)
        var edited = chat
        edited[edited.firstIndex { $0.id == "a1-1" }!].text = "Changed."
        assertSplitsAfresh(edited, keeping: firstTurn)
        assertSplitsAfresh(Array(chat.prefix(chat.firstIndex { $0.id == "end2" }!)), keeping: firstTurn)
        assertSplitsAfresh(chat.filter { $0.id != "end0" }, keeping: 0)
        assertSplitsAfresh(turn(0, steps: 30), keeping: 0)
        assertSplitsAfresh([], keeping: 0)
        XCTAssertEqual(TranscriptTurn.partition(chat, splittingAtRequests: true, reusing: []),
                       TranscriptTurn.partition(chat, splittingAtRequests: true))
    }

    func testFinishedTurnFoldsSteersButLiveRequestsStillSplit() {
        func tool(_ id: String) -> ChatMessage { ChatMessage(id: id, role: .tool, text: "", title: "rg", toolKind: .command) }
        let items = [
            tool("t0"),
            ChatMessage(id: "u1", role: .user, text: "Fix the loader.", title: "You"), tool("t1"),
            ChatMessage(id: "a1", role: .assistant, text: "Checking its callers.", title: "Azel"),
            ChatMessage(id: "u2", role: .user, text: "Also update the tests.", title: "You"), tool("t2"),
            ChatMessage(id: "a2", role: .assistant, text: "Done.", title: "Azel"),
            ChatMessage(id: "end1", role: .separator, text: "Took 9s", title: ""),
            ChatMessage(id: "u3", role: .user, text: "Thanks", title: "You"),
            ChatMessage(id: "u4", role: .user, text: "One more thing", title: "You"),
        ]
        let parts = TranscriptTurn.partition(items, splittingAtRequests: true)
        XCTAssertEqual(parts.map { $0.messages.map(\.id) }, [["t0", "u1", "t1", "a1", "u2", "t2", "a2"], ["u3"], ["u4"]])
        XCTAssertEqual(parts.map(\.ending?.id), ["end1", nil, nil])
        XCTAssertEqual(parts.map(\.finalReply), ["a2", nil, nil])
        XCTAssertEqual(parts[0].fold?.work, 2)
        XCTAssertEqual(parts[0].fold?.reply, 6)
        // Unsplit, the same turns hold every part's messages.
        XCTAssertEqual(TranscriptTurn.partition(items).map { $0.messages.count }, [7, 2])
    }

    func testSplittingALongTaskLaysItOutInRunsThatKeepTheirRowsAsItStreams() {
        var items = [ChatMessage(id: "u", role: .user, text: "Work through the list.", title: "You")]
        for step in 0..<40 {
            for call in 0..<3 { items.append(ChatMessage(id: "t\(step)-\(call)", role: .tool, text: "", title: "rg", toolKind: .command)) }
            items.append(ChatMessage(id: "a\(step)", role: .assistant, text: "Step \(step) is done.", title: "Azel"))
        }
        let parts = TranscriptTurn.partition(items, splittingAtRequests: true)
        XCTAssertEqual(parts.count, 40)
        XCTAssertEqual(parts.flatMap(\.messages).map(\.id), items.map(\.id))
        // The tool row stays intact and enters the viewport with its own
        // progress note. Only the first group also holds the request.
        for (step, part) in parts.enumerated() {
            let tools = (0..<3).map { "t\(step)-\($0)" }
            let request = step == 0 ? ["u"] : []
            XCTAssertEqual(part.messages.map(\.id), request + tools + ["a\(step)"])
        }
        XCTAssertNil(parts.last?.ending)

        // The reply streaming at the end grows its own part and leaves the others as they were.
        items[items.count - 1].text += String(repeating: " More detail.", count: 400)
        let grown = TranscriptTurn.partition(items, splittingAtRequests: true, reusing: parts)
        XCTAssertEqual(grown.map(\.id), parts.map(\.id))
        for (before, after) in zip(parts, grown).dropLast() {
            XCTAssertEqual(after.messages.withUnsafeBufferPointer(\.baseAddress), before.messages.withUnsafeBufferPointer(\.baseAddress))
        }

        // Unsplit, the task stays one turn.
        XCTAssertEqual(TranscriptTurn.partition(items).count, 1)
    }

    func testAFinishedTaskStaysWholeToFoldItsWork() {
        var items = [ChatMessage(id: "u", role: .user, text: "Work through the list.", title: "You")]
        for step in 0..<40 {
            items.append(ChatMessage(id: "t\(step)", role: .tool, text: "", title: "rg", toolKind: .command))
            items.append(ChatMessage(id: "a\(step)", role: .assistant, text: "Step \(step) is done.", title: "Azel"))
        }
        let finished = TranscriptTurn.partition(items + [ChatMessage(id: "end", role: .separator, text: "Took 3h 2m 1s", title: "")],
                                                splittingAtRequests: true)
        XCTAssertEqual(finished.count, 1)
        XCTAssertEqual(finished[0].fold?.work, 1)
        XCTAssertEqual(finished[0].fold?.reply, items.count - 1)

        // An interrupted task has no line to fold its work into, so it splits, and its last part ends the turn.
        let stopped = TranscriptTurn.partition(items + [ChatMessage(id: "end", role: .separator, text: "Interrupted", title: "")],
                                               splittingAtRequests: true)
        XCTAssertGreaterThan(stopped.count, 1)
        XCTAssertEqual(stopped.map(\.ending?.id), Array(repeating: nil, count: stopped.count - 1) + ["end"])
        XCTAssertEqual(Set(stopped.map(\.finalReply)), ["a39"])
    }
}

extension TranscriptSegmentsTests {
    func testInlineParenthesisEquationAcrossParagraphsStaysInOneSegment() {
        let intro = (0..<12).map(paragraph).joined(separator: "\n\n")
        let equation = "\\(" + String(repeating: "x+", count: 120) + "\n\ny\\)"
        let pieces = TranscriptSegments.split(intro + "\n\n" + equation + "\n\nEnd.\n", minimumLength: 80)
        XCTAssertTrue(pieces.contains { $0.contains(equation) })
        for suffix in [#"A single \(x+y\) expression."#, #"Print "\($0)" in Swift."#] {
            let reply = (0..<10).map { paragraph($0) + suffix }.joined(separator: "\n\n")
            XCTAssertGreaterThan(TranscriptSegments.split(reply, minimumLength: 80).count, 1)
        }
    }
}

extension TranscriptSegmentsTests {
    func testMoneyAndCodeSkipMathWhileCompleteExpressionsUseTheReader() {
        let intro = String(repeating: "Another paragraph. \n\n", count: 110)
        let parser = SegmentParser()
        for literal in ["Costs $25", "$100\n$90", "$1\r$2", "$1\r\n$2", "Unfinished $x",
                        #"Swift uses \(count) here."#, "Run `echo $HOME $SHELL`",
                        "~~~\n$$x$$\n~~~", "```sh\necho \"$v\" \"$x\"\n```"] {
            XCTAssertNotNil(parser.plainDocument(intro + literal), literal)
        }
        for math in [#"$x$"#, #"\(x\)"#, #"\[x\]"#, "$$\nx\n$$",
                     #"\begin{equation}x\end{equation}"#, "1. $2+2=4$", "[**$x$**](./doc.md)",
                     "`echo $HOME $SHELL`, then $x$.", "\\(x +\n\ny\\)"] {
            XCTAssertNil(parser.plainDocument(intro + math), math)
        }
    }
}

extension TranscriptSegmentsTests {
    func testLongMathWithReferenceFooterResolvesLinksOnBothSidesOfEverySplit() {
        for ending in ["\n", "\r\n"] {
            let blank = ending + ending
            let lines = (0..<170).map { index in
                paragraph(index) + " Prove $x^2$ in [the manual][guide] and [notes]."
            }
            let references = "[guide]: ./Guide.md#L22" + ending + "[notes]: https://example.org/notes"
            let source = lines.joined(separator: blank) + blank + references
            let segments = SegmentParser.segments(source)
            XCTAssertGreaterThan(segments.count, 8)
            XCTAssertEqual(segments.flatMap(blocks), blocks(source))
            XCTAssertTrue(segments.allSatisfy { blocks($0).allSatisfy { $0.contains("Guide.md#L22") } })
        }
    }

    func testMultilineMathUnclosedFencesAndHTMLKeepTheirReferenceScope() {
        let body = String(repeating: "Use [notes] and $x$ in this proof.\n\n", count: 500)
        for delimiter in ["~~~swift\n", "<pre>\n", "$$\nx\n", "\\(\ny\n"] {
            let source = body + delimiter + "\n[notes]: ./Guide.md"
            let parts = SegmentParser.segments(source)
            XCTAssertEqual(parts.flatMap(blocks), blocks(source))
        }
    }
}
