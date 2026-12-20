import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testDelayedDraftMeasurementCannotResizeANewerEdit() async throws {
        var height: CGFloat = 38
        let composer = MessageEditor(text: .constant(""), height: Binding(get: { height }, set: { height = $0 }),
                                     focusRequest: 0, sendKey: "Return", onSend: {})
        let coordinator = composer.makeCoordinator()
        let editor = MessageEditor.Editor(frame: CGRect(x: 0, y: 0, width: 500, height: 200))
        editor.string = String(repeating: "Pasted text\n", count: 16)
        coordinator.measure(editor)
        editor.string = "A quick edit"
        coordinator.measure(editor, deferred: false)
        XCTAssertEqual(height, 38)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(height, 38)
        editor.string = String(repeating: "Pasted text\n", count: 16)
        coordinator.measure(editor)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(height, 166)
    }

    func testCodeBackgroundFillsTheDraftThroughTheClosingFence() async throws {
        let window = window(GrowingEditor(), size: CGSize(width: 400, height: 240), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.first)
        let layout = try XCTUnwrap(editor.layoutManager)
        window.makeFirstResponder(editor)

        let list = "- Review `changes`\n  1. Check the editor\n     - Verify indentation"
        for addition in ["\(list)\n```swift\n", "let x = 1", "\n```", "\nAfter"] {
            editor.insertText(addition, replacementRange: editor.selectedRange())
            try await settle(window)
            let image = try bitmap(in: window)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            func shade(_ line: CGRect, fromRight distance: CGFloat) throws -> CGFloat {
                let point = editor.convert(CGPoint(x: editor.bounds.maxX - distance, y: line.midY), to: nil)
                let x = Int(point.x * scale)
                let y = Int((host.bounds.height - point.y) * scale)
                return try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).redComponent
            }
            var rows: [CGRect] = []
            layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) {
                line, _, _, _, _ in rows.append(line)
            }
            if !layout.extraLineFragmentRect.isEmpty { rows.append(layout.extraLineFragmentRect) }
            XCTAssertEqual(rows.count, editor.string.components(separatedBy: "\n").count)
            guard rows.count >= 4 else { return XCTFail("Missing the opening fence") }
            let plain = try shade(rows[0], fromRight: 2)
            let code = try shade(rows[3], fromRight: 200)
            XCTAssertGreaterThan(code, plain + 0.03)
            for (index, row) in rows.enumerated() {
                let expected = (3...5).contains(index) ? code : plain
                XCTAssertEqual(try shade(row, fromRight: 2), expected, accuracy: 0.01, "Row \(index) in \(editor.string)")
            }
        }
        if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
            _ = try visibleText(in: window, snapshot: "composer-markdown")
        }
    }

    func testTypingANewLineGrowsTheComposerWithoutScrollingTheDraft() async throws {
        let window = window(GrowingEditor(), size: CGSize(width: 600, height: 500), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let editor = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? MessageEditor.Editor }.first)
        window.makeFirstResponder(editor)
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        editor.insertText("Line 1", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        for line in 2...6 {
            let height = clip.bounds.height
            editor.insertNewline(nil)
            editor.insertText("Line \(line)", replacementRange: NSRange(location: NSNotFound, length: 0))
            drawFrame(window)
            XCTAssertEqual(clip.bounds.minY, 0, accuracy: 0.5, "line \(line) scrolled the draft")
            XCTAssertGreaterThan(clip.bounds.height, height, "line \(line) did not grow the editor")
            try await settle(window)
        }
    }
}

/// The composer's editor at the height it reports, as the composer sizes it.
private struct GrowingEditor: View {
    @State private var text = ""
    @State private var height: CGFloat = 38

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
            MessageEditor(text: $text, height: $height, focusRequest: 1, sendKey: "Return", onSend: {})
                .frame(height: height).padding(20)
        }
    }
}

extension FilePreviewTests {
    func testCompactBusyWorkspace() async throws {
        let store = DesktopStore()
        store.started = true
        store.catalogFailures = Set(Harness.allCases)
        store.selected = DesktopSession(["id": "sample", "name": "Investigate the Markdown preview when resized"], harness: .codex)
        store.messages = WorkspacePerformanceTests.transcript(turns: 2)
        store.busy = true
        store.models = [try XCTUnwrap(ModelChoice(["model": "gpt-6.3-astra", "displayName": "GPT-6.3 Astra"]))]
        store.model = "gpt-6.3-astra"
        store.effort = "persistent"
        store.permission = "Ask for approval"
        store.planMode = true
        store.fastMode = true
        store.draft = "Check the next two changes as well."
        let prefs = DesktopPreferences(directory: try directory())
        let nav = DesktopNavigation()
        let view = WorkspaceView().environment(store).environment(prefs).environment(nav)
        // Vision reads Geist's "rn" in "Stop turn" as "m" at 1x, the scale of CI's virtual display.
        let window = window(view, size: CGSize(width: 720, height: 480), acceptsKeys: true, backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let labels = try visibleText(in: window, snapshot: "compact")
        XCTAssertTrue(labels.contains { $0.0.contains("Astra") }, "\(labels)")
        store.notice = String(repeating: "The preview failed to open in this directory. ", count: 40)
        try await settle(window, 0.3)
        _ = try visibleText(in: window, snapshot: "compact-notice")
        store.draft = String(repeating: "More text to add.\n", count: 22)
        store.approval = ApprovalPrompt(id: "wait", source: .server(id: 1, method: "request"), harness: .codex,
                                        threadID: "sample", title: "Allow this command?",
                                        detail: String(repeating: "echo 'building'\n", count: 40),
                                        choices: ["decline", "accept", "acceptForSession", "cancel"], form: nil, requestedPermissions: [:])
        try await settle(window, 0.5)
        _ = try visibleText(in: window, snapshot: "compact-approval")
        store.queue = (0..<5).compactMap { QueuedMessage(["id": "q\($0)", "input": [["type": "text", "text": "Message \($0)"]]]) }
        store.attachments = [try XCTUnwrap(ComposerAttachment(url: URL(fileURLWithPath: "/tmp/tutorial.mp4")))]
        try await settle(window, 0.5)
        let queue = try visibleText(in: window, snapshot: "compact-queue")
        for action in ["Allow once", "Allow for session", "Decline", "Stop turn"] {
            XCTAssertTrue(queue.contains { $0.0.contains(action) }, "Missing \(action) in \(queue)")
        }
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageEditor.Editor }.first)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let rect = scroll.convert(scroll.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(rect.minY, 52, "The action row must fit beneath the draft")
        XCTAssertGreaterThanOrEqual(rect.height, 37)

        let row = try XCTUnwrap(queue.first { $0.0.contains("Message") }?.1)
        try clickQueuePencil(beside: row, in: window)
        try await settle(window)
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(field.string, "Message 0")
        field.selectAll(nil)
        field.insertText(String(repeating: "Queued instructions\n", count: 10) + "Last line",
                         replacementRange: field.selectedRange())
        try await settle(window)
        field.insertText(" complete", replacementRange: field.selectedRange())
        try await settle(window)
        let editing = try visibleText(in: window, snapshot: "compact-queue-editing")
        XCTAssertTrue(editing.contains { $0.0.contains("complete") }, "\(editing)")
        XCTAssertTrue(editing.contains { $0.0.contains("Allow for session") }, "\(editing)")
        XCTAssertGreaterThanOrEqual(scroll.convert(scroll.bounds, to: nil).minY, 52)
        XCTAssertTrue(window.firstResponder === field)
        let firstLine = try XCTUnwrap(editing.first { $0.0.contains("Queued instructions") })
        try clickQueuePencil(beside: firstLine.1, in: window)
        try await settle(window)
        XCTAssertFalse(window.firstResponder === field)
        _ = try center("Message", in: window)
    }

    // Both the pencil and Cancel sit one button in from the visible trailing edge.
    private func clickQueuePencil(beside point: CGPoint, in window: NSWindow) throws {
        let content = try XCTUnwrap(window.contentView)
        let clips = descendants(of: content).compactMap { $0 as? NSClipView }
        let visible = clips.map { $0.convert($0.bounds, to: nil) }.filter { $0.contains(point) }
        let right = try XCTUnwrap(visible.max { $0.width < $1.width }?.maxX)
        try click(CGPoint(x: right - 37, y: point.y), in: window)
    }

    func testPastingInTheLastVisibleQueueEditorKeepsTheCaretInView() async throws {
        for count in [5, 4] { try await checkLastEditor(count: count) }
    }

    private func checkLastEditor(count: Int) async throws {
        let store = DesktopStore()
        store.busy = true
        store.queue = (0..<count).compactMap { QueuedMessage(["id": "q\($0)", "input": [["type": "text", "text": "Message \($0)"]]]) }
        let prefs = DesktopPreferences(directory: try directory())
        let view = ComposerQueue().environment(store).environment(prefs)
        let window = window(view, size: CGSize(width: 400, height: 200), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let last = try await renderedCenter("Message 3", in: window, snapshot: "last-queue")
        if count > 4 { try clickQueuePencil(beside: last, in: window) }
        else { try click(CGPoint(x: 343, y: last.y), in: window) }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "Message 3")
        editor.selectAll(nil)
        editor.insertText(String(repeating: "Queued instructions\n", count: 12) + "Last line complete",
                          replacementRange: editor.selectedRange())
        try await settle(window)
        _ = try center("complete", in: window, snapshot: "last-queue-editor-\(count)")
        XCTAssertTrue(window.firstResponder === editor)
    }
}
