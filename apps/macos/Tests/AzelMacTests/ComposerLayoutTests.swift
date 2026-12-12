import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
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
            // The frame drawn right after the keystroke, before anything the run loop schedules for later.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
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
        let window = window(view, size: CGSize(width: 720, height: 480))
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
    }
}
