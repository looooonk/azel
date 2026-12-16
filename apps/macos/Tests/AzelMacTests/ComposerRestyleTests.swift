import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ComposerRestyleTests: XCTestCase {
    private let font = NSFont.systemFont(ofSize: 14)

    private func check(_ editor: MessageEditor.Editor, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(editor.draftText, editor.string, file: file, line: line)
        let actual = try XCTUnwrap(editor.textStorage)
        // A standalone storage fixes fallback fonts (including emoji)
        // differently from the native editor's text system.
        let reference = MessageEditor.Editor()
        reference.isRichText = editor.isRichText
        reference.string = editor.string
        let expected = try XCTUnwrap(reference.textStorage)
        var full = ComposerMarkdown(storage: expected, font: font, ink: .labelColor)
        full.apply()
        let intended = full.typingAttributes(at: editor.selectedRange().location)[.font] as? NSFont
        XCTAssertEqual(editor.typingAttributes[.font] as? NSFont, intended, file: file, line: line)
        if !actual.isEqual(to: expected) {
            // NSGlyphInfo instances for bullets compare by identity. Check
            // the glyph and the rest of the attributes separately.
            for offset in 0..<actual.length {
                var left = actual.attributes(at: offset, effectiveRange: nil)
                var right = expected.attributes(at: offset, effectiveRange: nil)
                let lhs = left.removeValue(forKey: .glyphInfo) as? NSGlyphInfo
                let rhs = right.removeValue(forKey: .glyphInfo) as? NSGlyphInfo
                if lhs?.glyphID != rhs?.glyphID || !(left as NSDictionary).isEqual(to: right) {
                    XCTFail("Different attributes at UTF-16 offset \(offset) near \(editor.string.suffix(80)). \(left) versus \(right)",
                            file: file, line: line)
                    return
                }
            }
        }
    }

    func testEditingLongPastesMatchesStylingTheWholeDocument() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let paragraphs = String(repeating: "A **strong** request with `code` and café. 🙂\n\n", count: 50)
        let examples = [
            paragraphs + "New **paragraph**",
            paragraphs + "    indented code",
            paragraphs + "```swift",
            paragraphs + "```swift\nlet argument",
            paragraphs + "A line\\\nfollowed by **text** and more",
            paragraphs + "- a wrapped item ending in a word ",
            paragraphs + "1. café\n2. text\n   1. Nested",
            paragraphs + "```swift\nlet value = 42",
            paragraphs + "~~~\n- example\n~~~\n\nNow *plain*",
            paragraphs + "[a reference][ref]\n\n[ref]: https://example.com",
            String(repeating: "Words without syntax ", count: 95),
            String(repeating: "- a **long** item\n", count: 110),
            String(repeating: "First\r\n\r\nSecond\r", count: 100)
        ]
        for sample in examples {
            editor.string = sample
            editor.styleDraft(font: font, ink: .labelColor)
            try check(editor)
            for chunk in ["text", " about ", "a", "?", " **bold", "**", "\n\nNext", " 🙂", "\n```", "\n", "ok"] {
                editor.insertText(chunk, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
                try check(editor)
            }
            for _ in 0..<7 {
                editor.deleteBackward(nil)
                try check(editor)
            }
            editor.insertText("changed", replacementRange: NSRange(location: 20, length: 2))
            try check(editor)
        }
    }

    func testEditsAtTheEndOfLongSingleLinesAndListsMatchFullStyling() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let words = String(repeating: "A note, version 2. ", count: 110)
        let bullets = String(repeating: "- **One** more point.\n", count: 100)
        let numbered = String(repeating: "888. Wide marker.\n", count: 100)
        for prefix in [words, words + "café 🙂 ", bullets + "- ", numbered + "2. ", numbered + "3. *Nested*\n   - "] {
            for replacement in ["**bold**", "    More", "~~~", "---", "# Title", "x\n- [more](file)",
                                "x\n   - nested", "x\n9999. wider", "x\n\n[ref]: /tmp", "x\n\n# Title"] {
                editor.string = prefix + "old"
                editor.styleDraft(font: font, ink: .labelColor)
                editor.insertText(replacement, replacementRange: NSRange(location: prefix.utf16.count, length: 3))
                try check(editor)
                editor.insertText(" `after`", replacementRange: editor.selectedRange())
                try check(editor)
            }
        }
    }

    func testDraftTextTracksEqualLengthEditsBeforeAndAfterRestyling() throws {
        let editor = MessageEditor.Editor()
        let prefix = String(repeating: "Proof of **correctness**. 🙂\n\n", count: 120)
        editor.string = prefix + "old"
        editor.styleDraft(font: font, ink: .labelColor)
        XCTAssertEqual(editor.draftText, prefix + "old")
        let storage = try XCTUnwrap(editor.textStorage)
        let tail = NSRange(location: prefix.utf16.count, length: 3)
        storage.replaceCharacters(in: tail, with: "new")
        XCTAssertEqual(editor.draftText, prefix + "new")
        editor.styleDraft(font: font, ink: .labelColor)
        XCTAssertEqual(editor.draftText, prefix + "new")
        storage.delegate = nil
        storage.replaceCharacters(in: tail, with: "end")
        XCTAssertEqual(editor.draftText, prefix + "end")
        editor.styleDraft(font: font, ink: .labelColor)
        XCTAssertEqual(editor.draftText, prefix + "end")
    }

    func testReplacingTheWholeDraftRestylesAnIdenticalPrefix() throws {
        let editor = MessageEditor.Editor()
        let prefix = String(repeating: "A **bold** word and `code`.\n\n", count: 90)
        editor.string = prefix + "first"
        editor.styleDraft(font: font, ink: .labelColor)
        editor.insertText(prefix + "second", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try check(editor)
        editor.insertText("```\n" + prefix + "last\n", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try check(editor)
        editor.insertText("```\n\nPlain", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        try check(editor)
    }

    func testChangingTheWidestListMarkerRecomputesEarlierIndents() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let rows = (1...99).map { "\($0). One longer line with **emphasis**" }
        editor.string = rows.joined(separator: "\n")
        editor.styleDraft(font: font, ink: .labelColor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        for operation in ["more text", "\n", "next", "\n", "\t", "list item", "\n", "**end**"] {
            if operation == "\n" { editor.insertNewline(nil) }
            else if operation == "\t" { editor.insertTab(nil) }
            else { editor.insertText(operation, replacementRange: editor.selectedRange()) }
            try check(editor)
        }
        let previous = (editor.string as NSString).range(of: "100.")
        editor.insertText("4.", replacementRange: previous)
        try check(editor)
    }

    func testInputMethodAndUndoLeaveTheOriginalFormattingIntact() throws {
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 440, height: 200),
                              styleMask: .titled, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let editor = MessageEditor.Editor(frame: window.contentLayoutRect)
        editor.isRichText = false
        editor.allowsUndo = true
        window.contentView = editor
        XCTAssertTrue(window.makeFirstResponder(editor))
        let initial = String(repeating: "A paragraph with `code`.\n\n", count: 85) + "Finish **here**"
        editor.string = initial
        editor.setSelectedRange(NSRange(location: initial.utf16.count, length: 0))
        editor.styleDraft(font: font, ink: .labelColor)
        editor.setMarkedText("nihon", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: editor.selectedRange())
        editor.styleDraft(font: font, ink: .labelColor)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.draftText, editor.string)
        editor.insertText("日本", replacementRange: editor.markedRange())
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(editor.string, initial + "日本")
        try check(editor)
        editor.breakUndoCoalescing()
        RunLoop.current.run(until: Date())
        editor.insertText(" more text", replacementRange: editor.selectedRange())
        RunLoop.current.run(until: Date())
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, initial + "日本")
        try check(editor)
    }

    func testFirstAndLastCharacterAfterACompleteDraftBlock() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let code = "```swift\n" + String(repeating: "let café = 42\n", count: 120)
        let example = code + "```\n\n"
        let prose = String(repeating: "A short **question** about a test. ", count: 60) + "\n\n"
        for prefix in [example, prose] {
            let end = prefix.utf16.count
            XCTAssertEqual(ComposerMarkdown.stablePrefix(in: prefix, now: prefix + "A", before: end), end)
            XCTAssertEqual(ComposerMarkdown.stablePrefix(in: prefix + "A", now: prefix, before: end), end)
            editor.string = prefix
            editor.styleDraft(font: font, ink: .labelColor)
            editor.insertText("A", replacementRange: NSRange(location: end, length: 0))
            try check(editor)
            editor.deleteBackward(nil)
            try check(editor)
        }
        let open = code + "\n"
        XCTAssertEqual(ComposerMarkdown.stablePrefix(in: open, now: open + "A", before: open.utf16.count), 0)
        XCTAssertEqual(ComposerMarkdown.stablePrefix(in: prose, now: prose + "[doc]: /tmp", before: prose.utf16.count), 0)
    }

    func testEditingInTheMiddleAndAtCommonMarkBoundaries() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let middle = String(repeating: "**Section** with *emphasis*.\n\n", count: 65)
        let after = String(repeating: "Another paragraph with `code`.\n\n", count: 65)
        for suffix in [after, "~~~text\n\n" + after + "~~~", "> " + after,
                       "- item\n- next\n\n" + after, "\n\n[ref]: https://example.com"] {
            for edit in ["# New heading\n", "```\n", "    ", "\n\n", "- ", "[ref]"] {
                editor.string = middle + suffix
                editor.styleDraft(font: font, ink: .labelColor)
                editor.insertText(edit, replacementRange: NSRange(location: middle.utf16.count, length: 0))
                try check(editor)
                editor.insertText("", replacementRange: NSRange(location: middle.utf16.count - 2, length: 2))
                try check(editor)
            }
        }
    }
}
