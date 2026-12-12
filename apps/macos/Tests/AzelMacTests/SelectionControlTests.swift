import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testOpenOptionsKeepsPrimaryActionAndDismissesWithEscape() async throws {
        let file = try directory().appendingPathComponent("Report.txt")
        try "Report".write(to: file, atomically: true, encoding: .utf8)
        var opened = 0
        let view = PreviewOpenMenu(url: file) { opened += 1 }
            .frame(maxWidth: .infinity, maxHeight: .infinity).popupHost().workspaceEscapeHost()
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        let open = try await renderedCenter("Open", in: window)
        try click(CGPoint(x: open.x + 24, y: open.y), in: window)
        _ = try await renderedCenter("Copy path", in: window, snapshot: "file-open-options")
        XCTAssertEqual(opened, 0)
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)
        XCTAssertTrue(try visibleText(in: window, matching: "Copy path").isEmpty)
        try click(open, in: window)
        XCTAssertEqual(opened, 1)
    }

    func testFileSearchFocusesQueryAndOpensTheSelectedLine() async throws {
        let root = try directory()
        let current = root.appendingPathComponent("notes.txt")
        let target = root.appendingPathComponent("answer.txt")
        try "Notes".write(to: current, atomically: true, encoding: .utf8)
        try "First line\nindigo".write(to: target, atomically: true, encoding: .utf8)
        var opened: PreviewFile?
        let view = FilePreview(file: PreviewFile(url: current), cwd: root.path)
            .popupHost().environment(\.openTranscriptFile, { opened = $0 })
            .environment(DesktopPreferences(directory: root))
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        let open = try await renderedCenter("Open", in: window)
        // For a plain text file the search icon immediately precedes the Open button.
        try click(CGPoint(x: open.x - 36, y: open.y), in: window)
        _ = try await renderedCenter("Search in files", in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("indigo", replacementRange: editor.selectedRange())
        _ = try await renderedCenter("answer.txt", in: window, snapshot: "file-search-results")
        try sendKey(125, "\u{f701}", to: window)
        try await settle(window)
        try sendKey(36, "\r", to: window)
        try await settle(window)
        XCTAssertEqual(opened?.url.resolvingSymlinksInPath(), target.resolvingSymlinksInPath())
        XCTAssertEqual(opened?.line, 2)
        XCTAssertTrue(try visibleText(in: window, matching: "answer.txt").isEmpty)
    }

    func testPressingReturnWhileRefiningSearchWaitsForTheNewMatch() async throws {
        let root = try directory()
        try "indigo".write(to: root.appendingPathComponent("previous.txt"), atomically: true, encoding: .utf8)
        let target = root.appendingPathComponent("latest.txt")
        try "Intro\r\nviolet".write(to: target, atomically: true, encoding: .utf8)
        var opened: [PreviewFile] = []
        let view = PreviewSearch(root: root.path) { opened.append($0) }.modifier(PopupKeyboardNavigation())
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        _ = try await renderedCenter("Search in files", in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("indigo", replacementRange: editor.selectedRange())
        _ = try await renderedCenter("previous.txt", in: window)
        editor.insertText("violet", replacementRange: NSRange(location: 0, length: 6))
        try sendKey(36, "\r", to: window)
        try await settle(window, 0.45)
        XCTAssertEqual(opened.map { $0.url.resolvingSymlinksInPath() }, [target.resolvingSymlinksInPath()])
        XCTAssertEqual(opened.first?.line, 2)
    }

    func testRepositoryContextMenuOpensBranchSelectorAndWaitsForConfirmation() async throws {
        let repo = try directory().appendingPathComponent("selector-work")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        _ = try WorkspaceChanges.git(repo.path, ["init", "-q", "-b", "main"])
        _ = try WorkspaceChanges.git(repo.path, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                                  "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Initial"])
        _ = try WorkspaceChanges.git(repo.path, ["branch", "review"])
        let store = DesktopStore()
        store.cwd = repo.path
        let view = RepositorySummary(navigation: InspectorNavigation())
            .frame(maxWidth: .infinity, maxHeight: .infinity).popupHost().workspaceEscapeHost().environment(store)
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        let row = try await renderedCenter("selector-work", in: window)
        for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: row, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .rightMouseDown ? 1 : 0))
            NSApp.postEvent(event, atStart: true)
            let queued = try XCTUnwrap(NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
                until: .distantPast, inMode: .default, dequeue: true))
            NSApp.sendEvent(queued)
        }
        try click(await renderedCenter("Switch branch", in: window, snapshot: "repository-actions"), in: window)
        try await settle(window)
        let sheet = try XCTUnwrap(window.attachedSheet)
        _ = try await renderedCenter("review", in: sheet, snapshot: "repository-branch-selector")
        try sendKey(125, "\u{f701}", to: sheet)
        try await settle(sheet)
        XCTAssertEqual(try WorkspaceChanges.git(repo.path, ["branch", "--show-current"]).trimmingCharacters(in: .newlines), "main")
        // The heading and the confirmation button have the same title. The button is below the choices.
        let confirm = try XCTUnwrap(visibleText(in: sheet, matching: "Switch branch").map(\.1).min(by: { $0.y < $1.y }))
        try click(confirm, in: sheet)
        try await settle(window, 0.4)
        XCTAssertEqual(try WorkspaceChanges.git(repo.path, ["branch", "--show-current"]).trimmingCharacters(in: .newlines), "review")
    }

    func sendKey(_ code: UInt16, _ characters: String, to window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }
}
