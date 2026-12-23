import AppKit
import XCTest
@testable import AzelMac

/// Drafts are written with `|` at the caret, or `[` and `]` around the selection.
@MainActor
final class ComposerListTests: XCTestCase {
    func testReturnContinuesBulletedAndNumberedItems() {
        XCTAssertEqual(newline("- one|"), "- one\n- |")
        XCTAssertEqual(newline("* one|"), "* one\n* |")
        XCTAssertEqual(newline("- one\n  + sub|"), "- one\n  + sub\n  + |")
        XCTAssertEqual(newline("- on|e"), "- on\n- |e")
        XCTAssertEqual(newline("- 🙂 face|"), "- 🙂 face\n- |")
        XCTAssertEqual(newline("1. one|\n2. two"), "1. one\n2. |\n3. two")
        XCTAssertEqual(newline("3) three|"), "3) three\n4) |")
        XCTAssertEqual(newline("9. nine|\n10. ten"), "9. nine\n10. |\n11. ten")
        XCTAssertEqual(newline("1. one\n   - sub|\n2. two"), "1. one\n   - sub\n   - |\n2. two")
    }

    func testListEditsKeepTheOriginalLineEndingsAndUTF16Selection() {
        XCTAssertEqual(newline("1. one|\r\n2. two"), "1. one\r\n2. |\r\n3. two")
        XCTAssertEqual(newline("- first\r\n- 🙂 last|"), "- first\r\n- 🙂 last\r\n- |")
        XCTAssertEqual(newline("- first\r- last|"), "- first\r- last\r- |")
        XCTAssertEqual(newline("- |\r\n- next"), "|\r\n- next")
        XCTAssertEqual(nest("- one\r\n- [two\r- 🙂 three]\n- four"), "- one\r\n  - [two\r  - 🙂 three]\n- four")
        XCTAssertEqual(deleteBackward("1. first\r\n2. |\r\n3. later"), "1. first\r\n|\r\n2. later")
    }

    func testLiteralFenceExamplesDoNotStartOrEndListEditing() {
        for literal in ["```", "~~~", "````swift"] {
            let sample = "````text\r\n" + literal + "\r\n- example|\r\n````"
            XCTAssertNil(newline(sample))
        }
        XCTAssertEqual(newline("~~~\n```\n~~~\n- next|"), "~~~\n```\n~~~\n- next\n- |")
    }

    func testReturnAtAnEmptyItemUnnestsItOrEndsTheList() {
        XCTAssertEqual(newline("- one\n- |"), "- one\n|")
        XCTAssertEqual(newline("- one\n  - |"), "- one\n- |")
        XCTAssertEqual(newline("1. one\n   1. |\n2. two"), "1. one\n2. |\n3. two")
    }

    func testReturnOutsideAnItemsTextIsLeftToTheEditor() {
        XCTAssertNil(newline("plain|"))
        XCTAssertNil(newline("|- one"))
        XCTAssertNil(newline("-| one"))
        XCTAssertNil(newline("- [on]e"))
        XCTAssertNil(newline("```\n- one|\n```"))
        XCTAssertNil(newline("1.5 apples|"))
        XCTAssertNil(newline("**bold**|"))
    }

    func testTabNestsItemsWithTheItemsNestedInThem() {
        XCTAssertEqual(nest("- one\n- tw|o"), "- one\n  - tw|o")
        XCTAssertEqual(nest("1. one\n2. two|\n3. three"), "1. one\n   1. two|\n2. three")
        XCTAssertEqual(nest("1. one\n   1. sub\n2. two|"), "1. one\n   1. sub\n   2. two|")
        XCTAssertEqual(nest("- one\n- two|\n  - child\n- three"), "- one\n  - two|\n    - child\n- three")
        XCTAssertEqual(nest("- one\n- [two\n- three]"), "- one\n  - [two\n  - three]")
        XCTAssertEqual(nest("- one\n\n- two|"), "- one\n\n  - two|")
    }

    func testTabStaysWithAListItemItCannotNest() {
        let first = ComposerLists("- one", selection: NSRange(location: 5, length: 0))
        XCTAssertTrue(first.selectsItem)
        XCTAssertNil(first.nest())
        XCTAssertNil(nest("para\n- one|"))
        XCTAssertFalse(ComposerLists("plain", selection: NSRange(location: 2, length: 0)).selectsItem)
        XCTAssertFalse(ComposerLists("```\n- code\n```", selection: NSRange(location: 6, length: 0)).selectsItem)
    }

    func testShiftTabUnnestsItemsAndRenumbersBothLevels() {
        XCTAssertEqual(unnest("1. one\n   1. two|\n2. three"), "1. one\n2. two|\n3. three")
        XCTAssertEqual(unnest("1. one\n   1. two|\n   2. sub"), "1. one\n2. two|\n   1. sub")
        XCTAssertEqual(unnest("- one\n  - two|\n    - child"), "- one\n- two|\n  - child")
        XCTAssertEqual(unnest("- one\n  - [two\n  - three]"), "- one\n- [two\n- three]")
        XCTAssertNil(unnest("- one|"))
    }

    func testBackspaceAfterAMarkerUnnestsTheItemOrRemovesTheMarker() {
        XCTAssertEqual(deleteBackward("- |one"), "|one")
        XCTAssertEqual(deleteBackward("- one\n  - |two"), "- one\n- |two")
        // A blank line keeps the list going, so the item after it follows the one before.
        XCTAssertEqual(deleteBackward("1. one\n2. |\n3. three"), "1. one\n|\n2. three")
        XCTAssertNil(deleteBackward("- o|ne"))
        XCTAssertNil(deleteBackward("-| one"))
        XCTAssertNil(deleteBackward("- [one]"))
    }

    func testListKeysEditTheDraftAndUndoInOneStep() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        let editor = MessageEditor.Editor(frame: window.contentLayoutRect)
        editor.allowsUndo = true
        window.contentView = editor
        XCTAssertTrue(window.makeFirstResponder(editor))
        var queued = 0
        editor.queue = { queued += 1 }
        func press(_ keyCode: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            editor.keyDown(with: event)
            // Undo groups the changes of each turn of the run loop, as it does each key a person presses.
            RunLoop.current.run(until: Date())
        }
        editor.insertText("1. one", replacementRange: editor.selectedRange())
        RunLoop.current.run(until: Date())
        try press(36, "\r", .shift)
        XCTAssertEqual(editor.string, "1. one\n2. ")
        editor.insertText("two", replacementRange: editor.selectedRange())
        RunLoop.current.run(until: Date())
        try press(48, "\t")
        XCTAssertEqual(editor.string, "1. one\n   1. two")
        XCTAssertEqual(queued, 0, "Tab in a list nests the item instead of queueing the draft.")
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(editor.string, "1. one\n2. two")
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "1. one\n   1. two")
        editor.setSelectedRange(NSRange(location: 13, length: 0))
        try press(51, "\u{7f}")
        XCTAssertEqual(editor.string, "1. one\n2. two")
        editor.selectAll(nil)
        editor.insertText("plain", replacementRange: editor.selectedRange())
        try press(48, "\t")
        XCTAssertEqual(queued, 1)

        // In a new chat, Shift-Tab still moves a nested item out before it switches the harness.
        var switched = 0
        editor.switchHarness = { switched += 1 }
        editor.selectAll(nil)
        editor.insertText("- one\n  - two", replacementRange: editor.selectedRange())
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(editor.string, "- one\n- two")
        XCTAssertEqual(switched, 0)
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(editor.string, "- one\n- two")
        XCTAssertEqual(switched, 1)
        editor.isEditable = false
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(switched, 1)
    }

    func testSwitchingHarnessesKeepsTheDraft() throws {
        let store = DesktopStore()
        let plugin = try XCTUnwrap(ComposerPlugin(["id": "docs", "name": "docs", "installed": true, "enabled": true]))
        let goal = try XCTUnwrap(ComposerGoal(["objective": "Ship it", "status": "active"]))
        var defaults = ChatDefaults()
        defaults[.claude].permission = "Accept edits"
        store.chatDefaults = defaults
        store.draft = "Fix the build"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("shot.png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
            .representation(using: .png, properties: [:])).write(to: image)
        store.attachments = [try XCTUnwrap(ComposerAttachment(url: image))]
        store.mentions = [plugin]
        store.goal = goal
        store.agentPlan = AgentPlan(mode: .disabled)
        var visited: [Harness] = []
        for _ in Harness.allCases {
            store.setHarness(store.harness.next)
            visited.append(store.harness)
            XCTAssertEqual(store.draft, "Fix the build")
            XCTAssertEqual(store.attachments.count, 1)
            XCTAssertEqual(store.agentPlan.mode, .disabled)
            XCTAssertEqual(store.permission, store.harness == .claude ? "Accept edits" : "Ask for approval")
            // Only Codex can use plugins and goals.
            XCTAssertEqual(store.mentions, store.harness == .codex ? [plugin] : [])
            XCTAssertEqual(store.goal, store.harness == .codex ? goal : nil)
        }
        XCTAssertEqual(visited, [.claude, .antigravity, .codex])

        store.setHarness(.claude)
        store.newChat()
        store.setHarness(.claude)
        store.setHarness(.codex)
        XCTAssertEqual(store.mentions, [], "Another draft's plugins don't come back.")
        XCTAssertNil(store.goal)
    }

    func testNestedMarkersMoveOneExtraEmPerLevelAndWrappedTextStaysAligned() throws {
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        for (marker, spaces) in [("- ", "  "), ("1. ", "   ")] {
            let editor = MessageEditor.Editor(frame: CGRect(x: 0, y: 0, width: 190, height: 300))
            editor.textContainer?.lineFragmentPadding = 0
            let source = "\(marker)outer\n\(spaces)\(marker)middle\n\(spaces)\(spaces)\(marker)inner item that wraps onto the next line"
            editor.string = source
            editor.styleDraft(font: font, ink: .labelColor)
            let layout = try XCTUnwrap(editor.layoutManager)
            layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
            func x(_ glyph: Int) -> CGFloat {
                layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + layout.location(forGlyphAt: glyph).x
            }

            let step = (spaces as NSString).size(withAttributes: [.font: font]).width + font.pointSize
            for (level, name) in ["outer", "middle", "inner"].enumerated() {
                let start = (source as NSString).range(of: name).location
                let glyph = layout.glyphIndexForCharacter(at: start - marker.utf16.count)
                XCTAssertEqual(x(glyph), CGFloat(level) * step, accuracy: 0.5, name)
            }
            let inner = layout.glyphIndexForCharacter(at: (source as NSString).range(of: "inner").location)
            var firstLine = NSRange()
            layout.lineFragmentRect(forGlyphAt: inner, effectiveRange: &firstLine)
            let wrapped = NSMaxRange(firstLine)
            XCTAssertLessThan(wrapped, layout.numberOfGlyphs)
            XCTAssertEqual(x(wrapped), x(inner), accuracy: 0.5)
            XCTAssertEqual(editor.string, source)
        }
    }

    func testRepeatedBulletMetricsRespectIndentationAndMarkerChanges() throws {
        let editor = MessageEditor.Editor()
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        let source = "- one\n- two\n  - nested\n  - repeated\n- three\n\n+ plus\n+ again\n\n1. number\n2. next"
        editor.string = source
        editor.styleDraft(font: font, ink: .labelColor)
        let storage = try XCTUnwrap(editor.textStorage)
        for marker in ["- one", "- two", "- nested", "- repeated", "- three", "+ plus", "+ again", "1. number", "2. next"] {
            let start = (source as NSString).range(of: marker).location
            let glyph = storage.attribute(.glyphInfo, at: start, effectiveRange: nil) as? NSGlyphInfo
            if marker.first?.isNumber == true {
                XCTAssertNil(glyph)
            } else {
                XCTAssertNotNil(glyph)
                let nested = marker == "- nested" || marker == "- repeated"
                let prefix = nested ? "  • " : "• "
                let width = (prefix as NSString).size(withAttributes: [.font: font]).width
                let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: start, effectiveRange: nil) as? NSParagraphStyle)
                XCTAssertEqual(paragraph.headIndent, ceil(width) + (nested ? font.pointSize : 0), accuracy: 0.5)
            }
        }
        XCTAssertEqual(editor.string, source)
    }

    private func newline(_ draft: String) -> String? { edit(draft) { $0.newline() } }
    private func nest(_ draft: String) -> String? { edit(draft) { $0.nest() } }
    private func unnest(_ draft: String) -> String? { edit(draft) { $0.unnest() } }
    private func deleteBackward(_ draft: String) -> String? { edit(draft) { $0.deleteBackward() } }

    private func edit(_ draft: String, _ change: (ComposerLists) -> ComposerListEdit?) -> String? {
        var text = draft as NSString
        let caret = text.range(of: "|")
        let selection: NSRange
        if caret.location != NSNotFound {
            text = text.replacingCharacters(in: caret, with: "") as NSString
            selection = NSRange(location: caret.location, length: 0)
        } else {
            let open = text.range(of: "[").location
            text = text.replacingCharacters(in: NSRange(location: open, length: 1), with: "") as NSString
            let close = text.range(of: "]").location
            text = text.replacingCharacters(in: NSRange(location: close, length: 1), with: "") as NSString
            selection = NSRange(location: open, length: close - open)
        }
        guard let edit = change(ComposerLists(text as String, selection: selection)) else { return nil }
        let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
        if edit.selection.length == 0 { return result.replacingCharacters(in: edit.selection, with: "|") }
        let closed = result.replacingCharacters(in: NSRange(location: NSMaxRange(edit.selection), length: 0), with: "]")
        return (closed as NSString).replacingCharacters(in: NSRange(location: edit.selection.location, length: 0), with: "[")
    }
}
