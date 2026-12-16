import AppKit
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    func testStylingLargeDraft() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let storage = NSTextStorage()
        let font = NSFont.systemFont(ofSize: 14)
        for chunk in ["A paragraph for the next review with some words in it. ", "A **strong** request with `code` and café.\n\n"] {
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: String(repeating: chunk, count: 500))
            var style = Frames()
            for _ in 0..<40 {
                storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "a")
                style.time {
                    var markup = ComposerMarkdown(storage: storage, font: font, ink: .labelColor)
                    markup.apply()
                }
            }
            style.report("style draft of \(storage.length) units")
        }
    }

    /// Include the NSTextView edit, selection, styling, layout and workspace update.
    func testEditingPastedDrafts() async throws {
        let workspace = try fixture()
        try await settle(workspace)
        func editor(in view: NSView) -> MessageEditor.Editor? {
            if let editor = view as? MessageEditor.Editor { return editor }
            for child in view.subviews {
                if let editor = editor(in: child) { return editor }
            }
            return nil
        }
        let view = try XCTUnwrap(editor(in: workspace.host))
        workspace.window.makeFirstResponder(view)
        let paragraph = "A **strong** request with `code` and café."
        let count = max(1, Int(ProcessInfo.processInfo.environment["AZEL_PERF_DRAFT_ROWS"] ?? "") ?? 500)
        let drafts = [
            ("short", paragraph),
            ("paragraphs", String(repeating: paragraph + "\n\n", count: count)),
            ("list", String(repeating: "- " + paragraph + "\n", count: count)),
            ("code", "```swift\n" + String(repeating: "let item: Int = 0\n", count: 2 * count) + "```\n\n"),
            ("plain", String(repeating: "A simple paragraph for the next review. ", count: count))
        ]
        let typed = ProcessInfo.processInfo.environment["AZEL_PERF_TYPED_TEXT"] ?? "A brief addition with `code`. Café!"
        for (name, text) in drafts {
            var paste = Frames(), typing = Frames(), deletion = Frames()
            paste.time {
                view.insertText(text, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
                flush(workspace)
            }
            try await settle(workspace)
            for character in typed {
                typing.time {
                    view.insertText(String(character), replacementRange: view.selectedRange())
                    flush(workspace)
                }
            }
            XCTAssertEqual(workspace.store.draft, text + typed)
            for _ in typed {
                deletion.time {
                    view.deleteBackward(nil)
                    flush(workspace)
                }
            }
            XCTAssertEqual(workspace.store.draft, text)
            paste.report("paste " + name)
            typing.report("type " + name)
            deletion.report("delete " + name)
        }
    }
}
