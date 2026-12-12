import XCTest
@testable import AzelMac

final class TranscriptPlainTextTests: XCTestCase {
    func testPlainTextKeepsHeadingsParagraphsListsAndCodeApart() {
        let text = """
        ## Summary

        Some **bold** [text](https://example.org)
        with *a* soft break.\\
        On another line.

        4. Read `Reader.swift`
        5. Write the tests
           - [x] First
           - [ ] Second

        ~~~swift
        if true {
            print("**literal**")
        }
        ~~~

        Done.
        """
        XCTAssertEqual(TranscriptPlainText.render(text, cwd: "/tmp"), """
        Summary

        Some bold text with a soft break.
        On another line.

        4. Read Reader.swift
        5. Write the tests
          [x] First
          [ ] Second

        if true {
            print("**literal**")
        }

        Done.
        """)
    }

    func testPlainTextSeparatesTableCellsAndPreservesCitationLabels() {
        let text = """
        > See :codex-file-citation{path="notes.md" title="Test notes"} and ![diagram](image.png).

        | Name | Text | Count |
        |---|---|---|
        | José | **revised** | 2 |
        | Lin | | 1 |
        """
        XCTAssertEqual(TranscriptPlainText.render(text, cwd: "/tmp"),
                       "See Test notes and diagram.\n\nName\tText\tCount\nJosé\trevised\t2\nLin\t\t1")
    }
}
