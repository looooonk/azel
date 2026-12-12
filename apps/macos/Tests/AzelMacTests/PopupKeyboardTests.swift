import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class PopupKeyboardTests: XCTestCase {
    func testComposerMenusChooseWithArrowsAndReturnAndCancelWithEscape() async throws {
        _ = NSApplication.shared
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        }
        defer { store.shutdown() }
        store.projects = try ["Alpha", "Beta", "Gamma"].map { name in
            try XCTUnwrap(DesktopProject(["id": name, "name": name, "roots": ["/tmp/\(name)"]]))
        }
        store.models = try ["First", "Second", "Third"].map { name in
            try XCTUnwrap(ModelChoice(["model": name, "displayName": name, "supportedReasoningEfforts":
                                        [["reasoningEffort": "low"], ["reasoningEffort": "high"]]]))
        }
        store.chooseModel("First")
        let navigation = DesktopNavigation()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let size = CGSize(width: 900, height: 620)
        let root = VStack { Spacer(); ComposerView().padding(16) }
            .frame(width: size.width, height: size.height).popupHost().environment(store)
            .environment(navigation).environment(prefs).environment(\.desktopMotion, nil)
        let driver = KeyboardTestWindow(root: root, size: size)
        defer { driver.window.orderOut(nil) }
        try await driver.settle()

        // The selected approval mode receives focus when its menu opens.
        try await driver.click(110, 37)
        try await driver.key(125, "\u{f701}")
        try await driver.key(36, "\r")
        XCTAssertEqual(store.permission, "Approve for me")
        try await driver.click(110, 37)
        try await driver.key(125, "\u{f701}")
        try await driver.key(53, "\u{1b}")
        XCTAssertEqual(store.permission, "Approve for me")

        try await driver.click(85, 127)
        try await driver.key(125, "\u{f701}")
        try await driver.key(125, "\u{f701}")
        try await driver.key(36, "\r")
        XCTAssertEqual(store.currentProject?.name, "Beta")

        // Typing immediately filters projects. Return accepts the visible match.
        try await driver.click(85, 127)
        try await driver.key(5, "g")
        try await driver.key(0, "a")
        try await driver.key(46, "m")
        XCTAssertEqual((driver.window.firstResponder as? NSTextView)?.string, "gam")
        try await driver.key(36, "\r")
        XCTAssertEqual(store.currentProject?.name, "Gamma")

        try await driver.click(775, 37)
        try await driver.key(36, "\r") // Open the model list from the effort panel.
        try await driver.key(125, "\u{f701}")
        try await driver.key(125, "\u{f701}")
        try await driver.key(126, "\u{f700}")
        try await driver.key(36, "\r")
        XCTAssertEqual(store.model, "Second")
        // With fast mode unavailable, navigation passes through Reset and reaches the slider.
        try await driver.key(125, "\u{f701}")
        try await driver.key(125, "\u{f701}")
        try await driver.key(124, "\u{f703}")
        XCTAssertEqual(store.effort, "high")
        try await driver.key(123, "\u{f702}")
        XCTAssertEqual(store.effort, "low")
        try await driver.key(124, "\u{f703}")
        XCTAssertEqual(store.effort, "high")
        try await driver.key(126, "\u{f700}")
        try await driver.key(36, "\r")
        XCTAssertEqual(store.effort, "low")
        try await driver.key(53, "\u{1b}")
        XCTAssertTrue(store.draft.isEmpty)
    }

    func testEscapeClosesRailPanelsBeforeUnderlyingSettings() async throws {
        let store = DesktopStore()
        store.started = true
        let navigation = DesktopNavigation()
        navigation.settings = .general
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        prefs.reduceMotion = true
        let size = CGSize(width: 960, height: 680)
        let root = WorkspaceView().environment(store).environment(prefs).environment(navigation)
        let driver = KeyboardTestWindow(root: root, size: size)
        defer { driver.window.orderOut(nil) }
        try await driver.settle()

        let railTop = driver.window.contentLayoutRect.maxY
        try await driver.click(25, railTop - 20) // Hide sidebar
        XCTAssertFalse(navigation.sidebar)
        try await driver.click(25, railTop - 20) // Show sidebar at the same point
        XCTAssertTrue(navigation.sidebar)

        try await driver.click(25, railTop - 105) // Projects
        XCTAssertEqual(navigation.sheet?.id, "projects")
        try await driver.key(53, "\u{1b}")
        XCTAssertNil(navigation.sheet)
        XCTAssertEqual(navigation.settings, .general)

        try await driver.click(25, railTop - 191) // More
        try await driver.key(53, "\u{1b}")
        XCTAssertEqual(navigation.settings, .general)
        try await driver.key(53, "\u{1b}")
        XCTAssertNil(navigation.settings)
    }

    func testSearchAndReturnSelectsBranchBeyondTheFirstPage() async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 520, height: 455)
        let choices = (0..<500).map { "topic-\($0)" } + ["origin/maintenance"]
        var chosen: String?
        let root = ChangeMenuPicker(title: "Base branch", label: "topic-1", choices: { choices },
                                    selected: "topic-1") { chosen = $0 }
            .frame(width: size.width, height: size.height, alignment: .top).popupHost().environment(\.desktopMotion, nil)
        let driver = KeyboardTestWindow(root: root, size: size)
        defer { driver.window.orderOut(nil) }
        try await driver.settle()
        try await driver.click(size.width / 2, size.height - 12)
        try await driver.key(46, "m")
        try await driver.key(0, "a")
        try await driver.key(34, "i")
        XCTAssertEqual((driver.window.firstResponder as? NSTextView)?.string, "mai")
        try await driver.key(36, "\r")
        XCTAssertEqual(chosen, "origin/maintenance")
    }

    func testArrowNavigationReachesOffscreenLazyRowsAndSkipsDisabledChoices() async throws {
        try await navigateLazyRows(count: 60, down: 32, interval: .milliseconds(40), expected: 33)
    }

    func testArrowBurstAndImmediateReturnConfirmTheFinalEnabledRow() async throws {
        try await navigateLazyRows(count: 60, down: 32, interval: .zero, expected: 33)
    }

    func testArrowOnOnlyChoiceDoesNotSwallowReturn() async throws {
        try await navigateLazyRows(count: 1, down: 1, interval: .zero, expected: 0)
    }

    private func navigateLazyRows(count: Int, down: Int, interval: Duration, expected: Int) async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 900, height: 620)
        var chosen: Int?
        let root = PopupButton(title: "Choose entry") { Text("Choose entry").padding(8) } rows: { dismiss in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(0..<count, id: \.self) { index in
                        SelectRow(title: "Entry \(index)") { chosen = index; dismiss() }.disabled(index == 8)
                    }
                }
            }.frame(height: 140)
        }
        .frame(width: size.width, height: size.height).popupHost().environment(\.desktopMotion, nil)
        let driver = KeyboardTestWindow(root: root, size: size)
        defer { driver.window.orderOut(nil) }
        try await driver.settle()
        try await driver.click(size.width / 2, size.height / 2)
        for _ in 0..<down { try await driver.key(125, "\u{f701}", delay: interval) }
        try await driver.key(36, "\r")
        // The key burst has no delays. Allow a loaded runner to lay out
        // every intermediate focus change before checking the result.
        let deadline = ContinuousClock.now + .seconds(4)
        while chosen == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(chosen, expected)
    }
}

@MainActor
private final class KeyboardTestWindow {
    let window: NSWindow

    init<Content: View>(root: Content, size: CGSize) {
        let host = NSHostingView(rootView: root)
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        window.makeKey()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(180))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func click(_ x: CGFloat, _ y: CGFloat) async throws {
        try clickTestWindow(window, at: CGPoint(x: x, y: y))
        try await settle()
    }

    func key(_ code: UInt16, _ text: String, delay: Duration = .milliseconds(160)) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        if delay == .zero { return }
        try await Task.sleep(for: delay)
        window.contentView?.layoutSubtreeIfNeeded()
    }
}
