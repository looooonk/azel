import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class DesktopUITests: XCTestCase {
    @MainActor
    func testPreferencesMigrateAndShortcutConflictsSurviveRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("preferences.json")
        try JSONEncoder().encode(["appearance": "Dark", "displayName": "Ada", "avatar": "leaf", "personalGreeting": "on"]).write(to: file)
        let prefs = DesktopPreferences(directory: directory)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file)), ["appearance": "Dark"])
        prefs.togglePin("demo")
        XCTAssertNotNil(prefs.setShortcut(Shortcut("cmd+q"), for: .search))
        XCTAssertNotNil(prefs.setShortcut(Shortcut("cmd+n"), for: .search))
        XCTAssertNil(prefs.setShortcut(Shortcut("cmd+shift+j"), for: .search))

        let reopened = DesktopPreferences(directory: directory)
        XCTAssertEqual(reopened.colorScheme, .dark)
        XCTAssertTrue(reopened.isPinned("demo"))
        XCTAssertEqual(reopened.shortcut(.search).label, "⇧⌘J")
        XCTAssertEqual(reopened.defaultDirectory, directory.appendingPathComponent("workspace").path)
        reopened.resetShortcuts()
        XCTAssertEqual(DesktopPreferences(directory: directory).shortcut(.search).value, "cmd+k")
    }

    @MainActor
    func testConversationTypefaceDefaultsAndSavedChoices() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Without an explicit choice, chat text follows the interface font.
        XCTAssertEqual(DesktopPreferences(directory: directory).conversationTypeface, .interface)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("preferences.json")
        for (saved, expected) in [("System", ConversationTypeface.interface), ("Interface", .interface),
                                  ("Open Sans", .openSans), ("Satoshi", .satoshi), ("macOS System", .system),
                                  ("Serif", .serif), ("Rounded", .rounded), ("Monospaced", .monospaced)] {
            try JSONEncoder().encode(["font": saved]).write(to: file)
            XCTAssertEqual(DesktopPreferences(directory: directory).conversationTypeface, expected)
        }
        DesktopPreferences(directory: directory).conversationTypeface = .system
        XCTAssertEqual(DesktopPreferences(directory: directory).conversationTypeface, .system)
        DesktopPreferences(directory: directory).conversationTypeface = .interface
        XCTAssertNil(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))["font"],
                     "The default is stored as absent so it keeps following the interface font.")
    }

    @MainActor
    func testEditorSendsReturnAndCommandReturnWithoutSubmittingMarkedText() throws {
        _ = NSApplication.shared
        let editor = MessageEditor.Editor()
        var submitted = 0
        editor.send = { submitted += 1 }
        func key(_ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           characters: "\r", charactersIgnoringModifiers: "\r",
                                           isARepeat: false, keyCode: 36))
        }
        editor.keyDown(with: try key())
        XCTAssertEqual(submitted, 1)
        editor.sendKey = "Command–Return"
        editor.keyDown(with: try key())
        XCTAssertEqual(submitted, 1)
        editor.keyDown(with: try key(.command))
        XCTAssertEqual(submitted, 2)
        editor.sendKey = "Return"
        editor.setMarkedText("仮", selectedRange: NSRange(location: 0, length: 1),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        editor.keyDown(with: try key())
        XCTAssertEqual(submitted, 2)
    }

    @MainActor
    func testOpenControlRedrawsWhenTheInterfaceFontChanges() async throws {
        struct LabelFixture: View {
            var body: some View { Text("iiiiiiiiiiiiii").font(DesktopFont.font(size: 20)).fixedSize() }
        }
        let original = ThemeRuntime.shared.snapshot
        defer { ThemeRuntime.shared.apply(original) }
        var snapshot = original
        snapshot.uiFont = "Geist"
        ThemeRuntime.shared.apply(snapshot)
        let host = NSHostingView(rootView: LabelFixture())
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 400, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        let before = host.fittingSize.width
        snapshot.uiFont = "Menlo"
        ThemeRuntime.shared.apply(snapshot)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, before + 25)
    }

    @MainActor
    func testDesktopWorkspaceAppearanceSnapshots() throws {
        _ = NSApplication.shared
        let appAppearance = NSApp.appearance
        defer { NSApp.appearance = appAppearance }
        let store = DesktopStore()
        // The test hosts the real workspace without launching either harness or reading local histories.
        store.started = true
        store.projects = [try XCTUnwrap(DesktopProject(["id": "sample", "name": "Example project", "color": "purple",
                                                       "roots": ["/tmp/project"]]))]
        store.models = [try XCTUnwrap(ModelChoice(["model": "example", "displayName": "Example model",
                                                   "supportedReasoningEfforts": [["reasoningEffort": "medium"]]]))]
        let session = try XCTUnwrap(DesktopSession(["id": "example", "name": "Review the greeting"], harness: .codex))
        store.sessions = [session]
        store.selected = session
        store.messages = [
            ChatMessage(id: "question", role: .user, text: "How does the greeting work?", title: ""),
            ChatMessage(id: "reply", role: .assistant,
                        text: "The `greet` function returns **Hello** followed by the *name*.\n\n```swift\ngreet(\"Ada\")\n```\n\n## Next steps", title: ""),
        ]
        store.model = "example"
        store.effort = "medium"
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let navigation = DesktopNavigation()
        let size = NSSize(width: 1180, height: 775)

        for dark in [false, true] {
            prefs.appearance = dark ? "Dark" : "Light"
            for page in [nil, SettingsPage.appearance] {
                navigation.settings = page
                let scheme: ColorScheme = dark ? .dark : .light
                let name = "\(page == nil ? "workspace" : "appearance")-\(dark ? "dark" : "light")"
                let content = WorkspaceView().themeHost(prefs)
                    .environmentObject(store).environmentObject(prefs)
                    .environmentObject(navigation).environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try attach(image, name: name)
                if dark && page == nil {
                    func composerFont(in view: NSView) -> NSFont? {
                        if let editor = view as? MessageEditor.Editor { return editor.font }
                        return view.subviews.lazy.compactMap { composerFont(in: $0) }.first
                    }
                    try assertDarkWorkspaceSnapshot(image, size: size, composerFont: XCTUnwrap(composerFont(in: host)))
                }
                func sample(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                    let px = Int(x / size.width * CGFloat(image.pixelsWide))
                    let py = Int(y / size.height * CGFloat(image.pixelsHigh))
                    let color = try XCTUnwrap(image.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB))
                    return color.redComponent
                }
                let canvas = try sample(1050, 400)
                XCTAssertTrue(dark ? canvas < 0.14 : canvas > 0.88, name)
                if page == nil {
                    // The composer floats above its contrasting canvas at the bottom of the window.
                    let composer = try sample(690, 720)
                    XCTAssertGreaterThan(abs(canvas - composer), 0.009, name)
                }
                if dark && page == .appearance {
                    window.setContentSize(NSSize(width: 720, height: 480))
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let narrow = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: narrow)
                    try attach(narrow, name: "appearance-compact")
                }
                window.orderOut(nil)
            }
        }
    }
    @MainActor
    private func attach(_ image: NSBitmapImageRep, name: String) throws {
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        add(attachment)
        if let out = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            let folder = URL(fileURLWithPath: out, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name + ".png"))
        }
    }

    @MainActor
    func testInspectorSnapshotsWithParentChildAndWorkingTreeChanges() async throws {
        _ = NSApplication.shared
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", workspace.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                 "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
            process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
            process.standardError = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let file = workspace.appendingPathComponent("Greeting.swift")
        try git(["init", "-q", "-b", "main"])
        try "let greeting = \"Welcome\"\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "Greeting.swift"])
        try git(["commit", "-qm", "Sample"])
        try "let greeting = \"Hello\"\nprint(greeting)\n".write(to: file, atomically: true, encoding: .utf8)

        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "parent", "name": "Review the greeting", "cwd": workspace.path], harness: .codex))
        let state = ThreadViewState()
        state.activity.record(["type": "subAgentActivity", "agentThreadId": "child", "agentPath": "/root/Review", "kind": "started"])
        state.activity.record(["type": "collabAgentToolCall", "receiverThreadIds": ["child"], "model": "Example model",
                               "agentsStates": ["child": ["status": "running", "message": "Reviewing the greeting."]]])
        store.threadStates[session.id] = state
        store.selected = session
        store.cwd = workspace.path
        let changes = try await WorkspaceChanges.load(at: workspace.path, scope: .worktree)
        XCTAssertEqual(changes.files.map(\.path), ["Greeting.swift"])
        XCTAssertEqual(changes.added, 2)
        XCTAssertEqual(changes.removed, 1)

        for tab in [InspectorTab.agents, .changes] {
            let navigation = InspectorNavigation()
            navigation.open(tab)
            let content = ConversationInspector(navigation: navigation).environmentObject(store).environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: -12_000, y: 0, width: 640, height: 420),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.alphaValue = 0
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var patchVisible = false
            var image: NSBitmapImageRep?
            repeat {
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                image = host.bitmapImageRepForCachingDisplay(in: host.bounds)
                if let image {
                    host.cacheDisplay(in: host.bounds, to: image)
                    if tab == .changes { patchVisible = containsSplitDiff(in: image) }
                }
            } while tab == .changes && !patchVisible && ContinuousClock.now < deadline
            if tab == .changes { XCTAssertTrue(patchVisible, "The split diff should show the deleted and added greeting side by side.") }
            try attach(XCTUnwrap(image), name: tab == .agents ? "subagents-dark" : "changes-dark")
        }
    }

    private func containsSplitDiff(in image: NSBitmapImageRep) -> Bool {
        // A replacement paints wide red and green bands on the same line. Sample across
        // the pane so scroll bars, insets, and the display scale can move either band.
        let columns = 48
        for y in stride(from: 0, to: image.pixelsHigh, by: max(1, image.pixelsHigh / 160)) {
            var deleted = 0
            var added = 0
            for column in 0..<columns {
                let x = (2 * column + 1) * image.pixelsWide / (2 * columns)
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                if r - max(g, b) > 0.025 { deleted += 1 }
                if deleted > 0, g - max(r, b) > 0.025 { added += 1 }
            }
            if deleted >= columns / 6 && added >= columns / 6 { return true }
        }
        return false
    }
}
