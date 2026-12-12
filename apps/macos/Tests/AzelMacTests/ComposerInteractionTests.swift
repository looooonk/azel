import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class ComposerInteractionTests: XCTestCase {
    func testEditingMarkdownPreservesSourceAndCaretAndStylesNestedRuns() throws {
        let editor = MessageEditor.Editor()
        editor.isRichText = false
        let source = "🟢 **bold _italic_**\n- bullet\n2. numbered\n\n```swift\nprint(1)\n```"
        editor.string = source
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        editor.styleDraft(font: font, ink: .labelColor)
        let storage = try XCTUnwrap(editor.textStorage)
        func attr(_ key: NSAttributedString.Key, at needle: String) -> Any? {
            storage.attribute(key, at: (source as NSString).range(of: needle).location, effectiveRange: nil)
        }
        let bold = try XCTUnwrap(attr(.font, at: "bold") as? NSFont)
        let italic = try XCTUnwrap(attr(.font, at: "italic") as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
        XCTAssertTrue(NSFontManager.shared.traits(of: italic).contains([.boldFontMask, .italicFontMask]))
        XCTAssertNotNil(attr(.glyphInfo, at: "-") as? NSGlyphInfo)
        XCTAssertGreaterThan(try XCTUnwrap(attr(.paragraphStyle, at: "numbered") as? NSParagraphStyle).headIndent, 0)
        XCTAssertTrue(try XCTUnwrap(attr(.font, at: "print") as? NSFont).isFixedPitch)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
        XCTAssertEqual(storage.string, source)
    }

    func testDraftRangesFollowMixedLineEndingsAndClearWhenMarkersAreRemoved() throws {
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        let storage = NSTextStorage()
        for newline in ["\r\n", "\r", "\n"] {
            let source = ["Déjà 🦊", "a **bold** word", "```", "line 1", "line 2", ""].joined(separator: newline)
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: source)
            var style = ComposerMarkdown(storage: storage, font: font, ink: .labelColor)
            style.apply()
            let index = (source as NSString).range(of: "bold").location
            let bold = try XCTUnwrap(storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
            XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
            let next = try XCTUnwrap(style.typingAttributes(at: storage.length)[.font] as? NSFont)
            XCTAssertTrue(next.isFixedPitch, newline.debugDescription)
            XCTAssertEqual(storage.string, source)
        }

        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "A simple response")
        storage.addAttribute(.backgroundColor, value: NSColor.red, range: NSRange(location: 0, length: storage.length))
        var plain = ComposerMarkdown(storage: storage, font: font, ink: .labelColor)
        plain.apply()
        XCTAssertNil(storage.attribute(.backgroundColor, at: 2, effectiveRange: nil))
        XCTAssertEqual(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont, font)
    }

    func testListItemsStartTheirTextPastTheWidestMarker() throws {
        let editor = MessageEditor.Editor(frame: CGRect(x: 0, y: 0, width: 260, height: 400))
        editor.isRichText = false
        editor.textContainer?.lineFragmentPadding = 0
        let source = "1. one\n2. two\n7. seven\n10. ten wraps past the right edge of this narrow composer\n11. \n\n"
            + "- bullet\n- list\n   1. first\n   4. fourth"
        editor.string = source
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        editor.styleDraft(font: font, ink: .labelColor)
        let layout = try XCTUnwrap(editor.layoutManager)
        layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
        let text = source as NSString
        func x(at index: Int) -> CGFloat {
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + layout.location(forGlyphAt: glyph).x
        }
        func x(_ needle: String) -> CGFloat { x(at: text.range(of: needle).location) }

        func width(_ marker: String) -> CGFloat { (marker as NSString).size(withAttributes: [.font: font]).width }
        XCTAssertNotEqual(width("1. "), width("7. "), "The editor font's digits differ in width.")
        let column = x("one")
        for needle in ["two", "seven", "ten"] { XCTAssertEqual(x(needle), column, accuracy: 0.01, needle) }
        var firstLine = NSRange()
        layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: text.range(of: "ten").location), effectiveRange: &firstLine)
        let wrapped = layout.characterIndexForGlyph(at: NSMaxRange(firstLine))
        XCTAssertLessThan(wrapped, text.range(of: "\n11").location, "The long item wraps.")
        XCTAssertEqual(x(at: wrapped), column, accuracy: 0.01, "Wrapped lines start with the item's text.")
        XCTAssertEqual(x(at: NSMaxRange(text.range(of: "11. "))), column, accuracy: 0.01, "An empty item's caret waits at the column.")
        XCTAssertEqual(x("fourth"), x("first"), accuracy: 0.01)
        XCTAssertEqual(x("list"), x("bullet"), accuracy: 0.01)
        XCTAssertEqual(editor.string, source)
    }

    func testModelListFitsAllShortCatalogRowsAndCapsLongCatalogs() throws {
        _ = NSApplication.shared
        let models = try (1...20).map { n in
            try XCTUnwrap(ModelChoice(["model": "model-\(n)", "displayName": "Model \(n)"]))
        }
        func height<V: View>(_ view: V) -> CGFloat {
            NSHostingView(rootView: view.font(DesktopFont.font(size: 12)).frame(width: 232)).fittingSize.height
        }
        let short = Array(models.prefix(8))
        let rows = VStack(spacing: 1) {
            ForEach(short) { model in
                SelectRow(title: model.name, selected: model.id == short[0].id) {}
            }
        }
        XCTAssertEqual(height(ModelList(models: short, selected: short[0].id) { _ in }), height(rows), accuracy: 1)
        XCTAssertEqual(height(ModelList(models: models, selected: models[0].id) { _ in }), 315, accuracy: 1)
    }

    func testFastModeAndEffortPanelInSmallWindow() async throws {
        _ = NSApplication.shared
        let runtime = #"""
        import json, sys
        goal = {"objective":"Read the example project and write a short plan", "status":"active", "timeUsedSeconds":163}
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req: continue
            plugin = {"id":"sample@local","name":"sample","installed":True,"enabled":True,"interface":{"displayName":"Sample plugin"}}
            result = {"marketplaces":[{"plugins":[plugin]}]} if req.get("method") == "plugin/installed" else {}
            if req.get("method") == "experimentalFeature/list": result = {"data":[{"name":"goals","enabled":True}]}
            if req.get("method") == "thread/goal/get": result = {"goal":goal}
            if req.get("method") == "thread/goal/set":
                goal.update(req["params"]); result = {"goal":goal}
            if req.get("method") == "thread/goal/clear": goal = None; result = {"cleared":True}
            print(json.dumps({"id":req["id"],"result":result}), flush=True)
        """#
        let store = DesktopStore { source in RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                          arguments: ["-u", "-c", runtime]) }
        defer { store.shutdown() }
        _ = try await store.connect(.codex)
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let size = CGSize(width: 720, height: 480)
        store.models = try (0..<20).map { n in
            let version = n == 0 ? "6.3" : "5.\(20 - n)"
            return try XCTUnwrap(ModelChoice(["model": "gpt-\(version)-astra", "displayName": "GPT-\(version)-Astra",
                                       "supportedReasoningEfforts": ["low", "xhigh", "ultra", "persistent"].map { ["reasoningEffort": $0] },
                                       "serviceTiers": n == 0 ? [["id": "priority"]] : []]))
        }
        store.chooseModel(store.models[0].id)
        let root = VStack { Spacer(); ComposerView().padding(16) }.frame(width: size.width, height: size.height)
            .background(PanelColor.canvas).popupHost().environment(store).environment(prefs)
            .environment(DesktopNavigation()).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func click(_ x: CGFloat, _ y: CGFloat) throws {
            try clickTestWindow(window, at: CGPoint(x: x, y: y))
        }
        func pressKey(_ code: UInt16, _ characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        }
        func snapshot(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] else { return }
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
        }
        try await settle()
        try click(585, 37)
        try await settle()
        try snapshot("compact-picker")
        try click(415, 118)
        try await settle()
        XCTAssertTrue(store.fastMode, "The bolt toggles fast mode without dismissing the panel.")
        try click(611, 78)
        try await settle()
        XCTAssertEqual(store.effort, "persistent")
        try snapshot("compact-fast-persistent")
        try pressKey(123, "\u{f702}")
        try await settle()
        XCTAssertEqual(store.effort, "ultra")
        try pressKey(123, "\u{f702}")
        try await settle()
        XCTAssertEqual(store.effort, "xhigh", "Clicking the slider gives it keyboard focus.")
        try pressKey(124, "\u{f703}")
        try await settle()
        XCTAssertEqual(store.effort, "ultra")
        try snapshot("compact-fast-ultra")
        // Clicking the effort title also opens the model catalog.
        try click(509, 127)
        try await settle()
        try snapshot("compact-model-list")
        // The second row is above the anchor at the minimum supported window height.
        try click(509, 339)
        try await settle()
        XCTAssertEqual(store.model, store.models[1].id)
        XCTAssertFalse(store.fastMode, "Changing to a standard-speed model clears the fast override.")
        store.chooseModel(store.models[0].id)
        try await settle()
        try click(100, 295)
        try await settle()
        try click(415, 118)
        XCTAssertFalse(store.fastMode, "Clicking the canvas dismisses the picker.")
        try click(585, 37)
        try await settle()
        try pressKey(53, "\u{1b}")
        try await settle()
        try click(415, 118)
        XCTAssertFalse(store.fastMode, "Escape dismisses the picker.")

        store.selected = DesktopSession(["id": "active-chat"], harness: .codex)
        store.busy = true
        try await settle()
        try click(37, 37)
        try await settle()
        try snapshot("active-add-menu")
        // The whole row, including whitespace near its right edge, selects the action.
        try click(674, 192)
        try await settle()
        XCTAssertTrue(store.planMode)
        XCTAssertTrue(store.busy)
        try click(37, 37)
        try await settle()
        try click(675, 138)
        try await settle()
        XCTAssertEqual(store.mentions.map(\.id), ["sample@local"])
        try snapshot("active-plugin-mention")

        store.mentions = []
        store.planMode = false
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "working"
        let session = try XCTUnwrap(store.selected)
        store.threadStates[session.id] = state
        try await store.readGoal(session, peer: store.connect(.codex))
        try await settle()
        try snapshot("active-goal-banner")
        try click(672, 127)
        try await settle()
        try snapshot("active-goal-details")
        try pressKey(53, "\u{1b}")
        try await settle()
        try click(650, 127)
        try await settle()
        XCTAssertEqual(store.goal?.status, "paused")
        XCTAssertTrue(store.busy)
        try click(622, 127)
        try await settle()
        XCTAssertNil(store.goal)
    }
}

@MainActor
final class ComposerEditorHeightTests: XCTestCase {
    /// Hosts the editor the way the composer does, recording each height it reports.
    private struct Host: View {
        @State var text: String
        @State private var height: CGFloat = 38
        let record: (CGFloat) -> Void

        var body: some View {
            MessageEditor(text: $text, height: $height, focusRequest: 0, sendKey: "Return") {}
                .frame(width: 360, height: height)
                .onChange(of: height) { _, new in record(new) }
        }
    }

    func testTypingInACodeBlockKeepsTheComposerHeight() async throws {
        _ = NSApplication.shared
        // A line in the middle of a closed block, and the empty last line of an open one.
        for (source, caret) in [("Before\n```\nlet value = 1\n```\nAfter", "let value = 1"), ("```swift\nlet a = 1\n", "")] {
            var heights: [CGFloat] = []
            let host = NSHostingView(rootView: Host(text: source) { heights.append($0) }.frame(width: 360, height: 200, alignment: .top))
            let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 360, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            func settle() async throws {
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            try await settle()
            func editor(in view: NSView) -> MessageEditor.Editor? {
                view as? MessageEditor.Editor ?? view.subviews.lazy.compactMap(editor).first
            }
            let text = try XCTUnwrap(editor(in: host))
            XCTAssertTrue(window.makeFirstResponder(text))
            let end = caret.isEmpty ? (source as NSString).length : NSMaxRange((source as NSString).range(of: caret))
            text.setSelectedRange(NSRange(location: end, length: 0))
            try await settle()
            func type(_ characters: String) async throws {
                for character in characters {
                    text.insertText(String(character), replacementRange: text.selectedRange())
                    try await settle()
                }
            }
            heights = []
            try await type("+ 2 * x")
            XCTAssertEqual(heights, [], "\(source.debugDescription) resized while typing on one of its code lines.")
            text.insertNewline(nil)
            try await settle()
            XCTAssertEqual(heights.count, 1, "A new line grows the composer once.")
            try await type("y")
            XCTAssertEqual(heights.count, 1, "\(source.debugDescription) resized when its new line got its first character.")
        }
    }

    func testOnlyAnOpenFenceTypesCodeOnTheLineAfterIt() throws {
        let font = try XCTUnwrap(DesktopFont.editorFont(size: 14))
        func styled(_ source: String) -> MessageEditor.Editor {
            let editor = MessageEditor.Editor()
            editor.string = source
            editor.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
            editor.styleDraft(font: font, ink: .labelColor)
            return editor
        }
        func typesCode(_ source: String) -> Bool {
            (styled(source).typingAttributes[.font] as? NSFont)?.isFixedPitch == true
        }
        for open in ["```swift\nlet a = 1\n", "```\n", "~~~\ncode\n\n"] { XCTAssertTrue(typesCode(open), open.debugDescription) }
        for closed in ["```\ncode\n```\n", "prose\n"] { XCTAssertFalse(typesCode(closed), closed.debugDescription) }
        for source in ["```\ncode\n```\nAfter", "    ```\n\nAfter"] {
            let storage = styled(source).textStorage
            let after = storage?.attribute(.font, at: (source as NSString).range(of: "After").location, effectiveRange: nil) as? NSFont
            XCTAssertEqual(after?.isFixedPitch, false, "\(source.debugDescription) styled the paragraph after its code as code.")
        }
    }
}

@MainActor
final class ComposerEditorClickTests: XCTestCase {
    func testClickOnTheEmptyLineAfterATrailingNewlinePlacesTheCaretThere() async throws {
        _ = NSApplication.shared
        for source in ["first\n", "first\n\n"] {
            let host = NSHostingView(rootView: MessageEditor(text: .constant(source), height: .constant(60), focusRequest: 0,
                                                             sendKey: "Return") {}.frame(width: 360, height: 60))
            let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 360, height: 60),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            func editor(in view: NSView) -> MessageEditor.Editor? {
                view as? MessageEditor.Editor ?? view.subviews.lazy.compactMap(editor).first
            }
            let text = try XCTUnwrap(editor(in: host))
            let line = try XCTUnwrap(text.layoutManager).extraLineFragmentRect
            XCTAssertFalse(line.isEmpty)
            // Put the caret on the first line, then click the empty last line.
            try clickTestWindow(window, at: text.convert(CGPoint(x: 2, y: 4), to: nil))
            try clickTestWindow(window, at: text.convert(CGPoint(x: 40, y: line.midY), to: nil))
            XCTAssertEqual(text.selectedRange(), NSRange(location: (source as NSString).length, length: 0), source.debugDescription)
        }
    }
}
