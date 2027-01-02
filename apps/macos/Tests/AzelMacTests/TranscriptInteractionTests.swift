import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testUserHoverShowsActionsUnderTheBubble() async throws {
        let message = ChatMessage(id: "hover", role: .user, text: "What about now?", title: "", sentAt: Date())
        let window = window(VStack { TranscriptRows(messages: [message], cwd: "/tmp") }
            .padding(16).environment(DesktopPreferences(directory: try directory())), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let bubble = try await renderedCenter("What about now?", in: window)
        let host = try XCTUnwrap(window.contentView)
        let region = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageHoverRegion.Region }.first)
        func hover(_ type: NSEvent.EventType, at point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [],
                                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil,
                                                            eventNumber: 1, trackingNumber: 0, userData: nil))
            if type == .mouseEntered { region.mouseEntered(with: event) } else { region.mouseExited(with: event) }
        }
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Today") })
        XCTAssertTrue(region.bounds.contains(region.convert(bubble, from: nil)))
        try hover(.mouseEntered, at: bubble)
        let footer = try await renderedCenter("Today", in: window, snapshot: "user-message-hover")
        XCTAssertLessThan(footer.y, bubble.y)
        XCTAssertTrue(region.bounds.contains(region.convert(footer, from: nil)))
        try hover(.mouseExited, at: .zero)
        try await settle(window)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Today") })
    }

    func testToolDisclosureSeparatesItsInputAndOutputBelowTheCall() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let call = try XCTUnwrap(ChatMessage.fromItem(["id": "tool", "type": "dynamicToolCall", "tool": "lookup",
            "arguments": ["name": "example"], "contentItems": [["text": "Result goes here"]], "status": "completed"]))
        let window = window(ToolGroup(calls: [call], cwd: "/tmp").padding(16).environment(prefs), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let row = try await renderedCenter("lookup", in: window, where: { $0.y < 390 })
        try click(row, in: window)
        let output = try await renderedCenter("Result goes here", in: window, snapshot: "tool-input-and-output")
        let input = try center("example", in: window)
        XCTAssertLessThan(output.y, input.y)
        XCTAssertLessThan(input.y, row.y)
        try click(row, in: window)
        try await settle(window, 0.3)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Result goes here") })
    }

    // Mark the native track even if the knob fades while the test window is idle.
    private func markTrack(_ scroller: NSScroller) {
        let marker = NSBox(frame: scroller.bounds)
        marker.boxType = .custom
        marker.borderWidth = 0
        marker.fillColor = .white
        marker.autoresizingMask = [.width, .height]
        scroller.addSubview(marker)
    }

    func testConversationDetailsKeepsTheTranscriptScrollbarAtTheRightEdge() async throws {
        let store = DesktopStore()
        store.cwd = try directory().path
        store.messages = (0..<40).map { ChatMessage(id: "reply-\($0)", role: .assistant, text: "Passage \($0)", title: "") }
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector).environment(store).environment(navigation)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 1080, height: 600))
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let probe = try XCTUnwrap(descendants(of: host).compactMap { $0 as? TranscriptScrollPosition.Probe }.first)
        let scroll = try XCTUnwrap(probe.enclosingScrollView)
        scroll.scrollerStyle = .legacy
        markTrack(try XCTUnwrap(scroll.verticalScroller))
        for visible in [false, true, false] {
            navigation.inspector.summaryVisible = visible
            try await settle(window)
            let scroller = try XCTUnwrap(scroll.verticalScroller)
            XCTAssertFalse(scroller.isHidden)
            XCTAssertEqual(host.convert(scroller.bounds, from: scroller).maxX, host.bounds.maxX, accuracy: 1)
            if visible {
                XCTAssertLessThanOrEqual(host.convert(probe.bounds, from: probe).maxX, host.bounds.maxX - 300)
                if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
                    _ = try visibleText(in: window, snapshot: "details-transcript-scrollbar")
                }
            }
        }
    }

    func testSwitchingToLongChatPlacesNewestReplyDuringFirstLayout() async throws {
        let store = DesktopStore()
        store.started = true
        let navigation = DesktopNavigation()
        let prefs = DesktopPreferences(directory: try directory())
        let root = ChatWorkspace(inspector: navigation.inspector)
            .environment(store).environment(prefs).environment(navigation)
        let window = window(root, size: CGSize(width: 780, height: 600))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        try await settle(window, 0.4)

        func draw() {
            RunLoop.current.run(until: Date())
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func lastLine() throws -> CGRect {
            let line = try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }
                .first { $0.string == "Latest passage 59" })
            return line.convert(line.bounds, to: host)
        }
        store.selected = try XCTUnwrap(DesktopSession(["id": "long"], harness: .codex))
        store.messages = (0..<60).flatMap { index in
            [ChatMessage(id: "a\(index)", role: .assistant, text: "Latest passage \(index)", title: ""),
             ChatMessage(id: "s\(index)", role: .separator, text: "", title: "")]
        }
        // Do not yield to the queued scroll observer before checking the first layout.
        draw()
        let initial = try lastLine()
        XCTAssertTrue(host.bounds.contains(initial))
        try await settle(window, 0.35)
        XCTAssertEqual(try lastLine().midY, initial.midY, accuracy: 1)
    }

    func testSwitchingSessionsOnlyRevealsTheSettledTranscriptScrollbar() async throws {
        let store = DesktopStore()
        store.started = true
        let navigation = DesktopNavigation()
        let prefs = DesktopPreferences(directory: try directory())
        let first = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        let second = try XCTUnwrap(DesktopSession(["id": "two"], harness: .claude))
        let history = (0..<60).map { ChatMessage(id: "reply-\($0)", role: .assistant, text: "Passage \($0)", title: "") }
        store.selected = first
        store.messages = history
        let window = window(ChatWorkspace(inspector: navigation.inspector).environment(store)
            .environment(prefs).environment(navigation))
        defer { window.orderOut(nil) }
        func transcript() throws -> NSScrollView {
            let probes = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? TranscriptScrollPosition.Probe }
            XCTAssertEqual(probes.count, 1)
            return try XCTUnwrap(probes.first?.enclosingScrollView)
        }
        func knobContrast(_ scroll: NSScrollView) throws -> CGFloat {
            let image = try bitmap(in: window)
            let host = try XCTUnwrap(window.contentView)
            let scroller = try XCTUnwrap(scroll.verticalScroller)
            func gray(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
                let point = host.convert(CGPoint(x: x, y: y), from: scroller)
                let px = Int(point.x / host.bounds.width * CGFloat(image.pixelsWide))
                let py = Int((host.isFlipped ? point.y : host.bounds.height - point.y) / host.bounds.height * CGFloat(image.pixelsHigh))
                return image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)?.redComponent ?? 0
            }
            return stride(from: 18, to: scroller.bounds.height - 2, by: 2).map { y in
                abs(gray(scroller.bounds.midX, y) - gray(-4, y))
            }.max() ?? 0
        }
        try await settle(window, 0.4)
        for session in [second, first] {
            store.selected = session
            store.messages = Array(history.prefix(40))
            store.loading = true
            try await settle(window, 0.05)
            let scroll = try transcript()
            scroll.scrollerStyle = .legacy
            markTrack(try XCTUnwrap(scroll.verticalScroller))
            try await settle(window, 0.03)
            XCTAssertLessThan(try knobContrast(scroll), 0.02)
            store.messages = history
            store.loading = false
            try await settle(window, 0.5)
            XCTAssertTrue(scroll === (try transcript()))
            XCTAssertGreaterThan(try knobContrast(scroll), 0.03)
            let doc = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(scroll.documentVisibleRect.maxY, doc.bounds.maxY, accuracy: 2)
        }
    }
}

extension FilePreviewTests {
    func testDetailsPaneSlidesChatWithoutOvershootingWhenConversationDetailsAreOpen() async throws {
        let store = DesktopStore()
        store.cwd = try directory().path
        store.messages = [ChatMessage(id: "reply", role: .assistant, text: "Inspect the changes", title: "")]
        store.draft = "Keep this draft"
        let navigation = DesktopNavigation()
        let inspector = navigation.inspector
        inspector.summaryVisible = true
        let view = ChatWorkspace(inspector: inspector).environment(store).environment(navigation)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .linear(duration: 0.8))
        let window = window(view, size: CGSize(width: 1260, height: 520), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).first { $0 is MessageEditor.Editor })
        let transcript = try XCTUnwrap(descendants(of: host).first { $0 is TranscriptScrollPosition.Probe })
        XCTAssertTrue(window.makeFirstResponder(editor))
        func x(_ view: NSView) -> CGFloat { host.convert(view.bounds, from: view).midX }
        // With the summary open the chat has 960 points. Docking the inspector
        // leaves 629 points and the summary becomes an overlay.
        let wide: CGFloat = 960 / 2
        let narrow: CGFloat = 629 / 2
        XCTAssertEqual(x(editor), wide, accuracy: 1)
        for opening in [true, false] {
            if opening { inspector.open(.sources) } else { inspector.pages.toggleVisibility() }
            try await settle(window, 0.35)
            let editorX = x(editor)
            let transcriptX = x(transcript)
            XCTAssertGreaterThan(editorX, narrow + 1)
            XCTAssertLessThan(editorX, wide - 1)
            XCTAssertLessThanOrEqual(host.convert(editor.bounds, from: editor).maxX, opening ? 629 : 960)
            if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
                _ = try visibleText(in: window, snapshot: "inspector-with-summary-\(opening)")
            }
            let target = opening ? narrow : wide
            let deadline = ContinuousClock.now + .seconds(2)
            while abs(x(editor) - target) > 1, ContinuousClock.now < deadline {
                try await settle(window, 0.02)
            }
            XCTAssertEqual(x(editor), target, accuracy: 1)
            // A legacy scrollbar narrows only the transcript. Compare the
            // remaining travel of each view relative to its own destination.
            XCTAssertEqual(x(transcript), opening ? transcript.bounds.width / 2 : wide, accuracy: 1)
            XCTAssertEqual(transcriptX - x(transcript), editorX - x(editor), accuracy: 2)
            XCTAssertTrue(window.firstResponder === editor)
        }
    }

    func testConversationDetailsSlidesWithTheLiveTranscriptAndEditor() async throws {
        let store = DesktopStore()
        store.cwd = try directory().path
        store.selected = DesktopSession(["id": "motion", "name": "Review changes"], harness: .codex)
        store.messages = [ChatMessage(id: "reply", role: .assistant, text: "Inspect the changes", title: "")]
        store.busy = true
        store.draft = "Keep this draft"
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector).environment(store).environment(navigation)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .linear(duration: 0.8))
        let window = window(view, size: CGSize(width: 980, height: 520), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let host = try XCTUnwrap(window.contentView)
        let editor = try XCTUnwrap(descendants(of: host).first { $0 is MessageEditor.Editor })
        let transcript = try XCTUnwrap(descendants(of: host).first { $0 is TranscriptScrollPosition.Probe })
        XCTAssertTrue(window.makeFirstResponder(editor))
        func x(_ view: NSView) -> CGFloat { host.convert(view.bounds, from: view).midX }
        let views = [editor, transcript]
        let initial = views.map(x)
        XCTAssertEqual(initial[0], initial[1], accuracy: 1)
        for visible in [true, false] {
            navigation.inspector.summaryVisible = visible
            try await settle(window, 0.35)
            let positions = views.map(x)
            let slide = initial[0] - positions[0]
            XCTAssertGreaterThan(slide, 10)
            XCTAssertLessThan(slide, 140)
            XCTAssertEqual(initial[1] - positions[1], slide, accuracy: 6)
            if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
                _ = try visibleText(in: window, snapshot: "details-sliding-\(visible)")
            }
            // The first animation frame can arrive late on a busy Mac.
            // Check the endpoint of both views after observing the slide.
            let targets = initial.map { $0 - (visible ? 150 : 0) }
            let deadline = ContinuousClock.now + .seconds(2)
            func reachedEnd() -> Bool {
                zip(targets, views).allSatisfy { target, view in abs(x(view) - target) <= 1 }
            }
            while !reachedEnd(), ContinuousClock.now < deadline {
                try await settle(window, 0.02)
            }
            for (target, view) in zip(targets, views) {
                XCTAssertEqual(x(view), target, accuracy: 1)
            }
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(store.draft, "Keep this draft")
        }
    }
}

extension FilePreviewTests {
    func testTurnActionsAndSteersInTheRenderedTranscript() async throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
        let state = ThreadViewState()
        store.selected = session
        store.threadStates[session.id] = state
        store.draft = "An unsent draft"
        let prompt = "Review the changes\n- Check `parser.swift`"
        state.items = [
            ChatMessage(id: "request", role: .user, text: prompt, title: "You", sentAt: Date()),
            ChatMessage(id: "progress", role: .assistant, text: "Reading the diff.", title: "Azel"),
            ChatMessage(id: "steer", role: .user, text: "Include the tests", title: "You"),
            ChatMessage(id: "answer", role: .assistant, text: "The changes look good.", title: "Azel"),
        ] + ChatMessage.turnEnding(["id": "turn", "status": "completed", "durationMs": 8000])
        store.updateDisplay()
        let prefs = DesktopPreferences(directory: try directory())
        prefs.sendKey = "Command–Return"
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector).workspaceEscapeHost()
            .environment(store).environment(prefs).environment(navigation)
        let window = window(view, size: CGSize(width: 730, height: 560), acceptsKeys: true, backingScale: 2)
        defer { window.orderOut(nil) }
        let bubble = try await renderedCenter("Review the changes", in: window)
        let host = try XCTUnwrap(window.contentView)
        let region = try XCTUnwrap(descendants(of: host).compactMap { $0 as? MessageHoverRegion.Region }.first)
        let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: bubble, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 0, userData: nil))
        region.mouseEntered(with: event)
        let footer = try await renderedCenter("Today", in: window, snapshot: "turn-actions")
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Include the tests") })
        let right = region.convert(region.bounds, to: nil).maxX
        try click(CGPoint(x: right - 45, y: footer.y), in: window)
        try await settle(window)
        let edit = try XCTUnwrap(store.editingPrompt)
        XCTAssertEqual(edit.text, prompt)
        XCTAssertNil(window.attachedSheet)
        func composer() throws -> MessageEditor.Editor {
            let editors = descendants(of: host).compactMap { $0 as? MessageEditor.Editor }
            XCTAssertEqual(editors.count, 1)
            return try XCTUnwrap(editors.first)
        }
        let editor = try composer()
        // SwiftUI installs the editor before the next main-queue turn gives it focus.
        let deadline = ContinuousClock.now + .seconds(2)
        while window.firstResponder !== editor, ContinuousClock.now < deadline {
            try await settle(window, 0.02)
        }
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, prompt)
        let code = (prompt as NSString).range(of: "parser.swift")
        let font = try XCTUnwrap(editor.textStorage?.attribute(.font, at: code.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(font.isFixedPitch)
        try sendKey(36, "\r", to: window)
        editor.insertText("Run **tests**", replacementRange: editor.selectedRange())
        _ = try await renderedCenter("Save and retry", in: window, snapshot: "prompt-editor")
        XCTAssertEqual(edit.text, prompt + "\n- Run **tests**")
        XCTAssertEqual(store.draft, "An unsent draft")
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)
        XCTAssertNil(store.editingPrompt)
        XCTAssertEqual(try composer().string, "An unsent draft")
        try click(try await renderedCenter("Worked for", in: window), in: window)
        _ = try await renderedCenter("Include the tests", in: window, snapshot: "turn-expanded")
    }
}

extension FilePreviewTests {
    func testPromptEditStaysWithItsChatAndSurvivesARejectedRetry() async throws {
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .claude))
        let state = ThreadViewState()
        state.resumed = true
        let mention: JSONObject = ["type": "mention", "name": "Test", "path": "plugin://test"]
        let input = DesktopStore.turnInput("Original", attachments: [mention])
        let request = try XCTUnwrap(ChatMessage.outgoing(id: "request", input: input))
        state.items = [request] + ChatMessage.turnEnding(["id": "turn", "status": "completed"])
        store.threadStates[session.id] = state
        store.open(session)
        store.draft = "Keep this draft"
        let audio = try XCTUnwrap(ComposerAttachment(url: URL(fileURLWithPath: "/tmp/audio.wav")))
        store.attachments = [audio]
        let edit = try XCTUnwrap(store.editTarget(request))
        store.editingPrompt = edit
        edit.text = "Check **this** instead."
        store.newChat()
        XCTAssertNil(store.editingPrompt)
        XCTAssertTrue(store.draft.isEmpty)
        XCTAssertTrue(store.attachments.isEmpty)
        store.open(session)
        XCTAssertTrue(store.editingPrompt === edit)
        XCTAssertNil(store.editTarget(request))

        // A new turn arrived elsewhere. Return must attempt the retry, never send the ordinary draft.
        state.items += ChatMessage.turnEnding(["id": "new", "status": "completed"])
        store.updateDisplay()
        let navigation = DesktopNavigation()
        let view = ChatWorkspace(inspector: navigation.inspector).environment(store).environment(navigation)
            .environment(DesktopPreferences(directory: try directory()))
        let window = window(view, size: CGSize(width: 365, height: 480), acceptsKeys: true, backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? MessageEditor.Editor)
        XCTAssertEqual(editor.string, "Check **this** instead.")
        try sendKey(36, "\r", to: window)
        _ = try await renderedCenter("conversation changed", in: window, snapshot: "prompt-editor-error")
        XCTAssertTrue(store.editingPrompt === edit)
        XCTAssertEqual(edit.attachments.first?["path"] as? String, "plugin://test")
        XCTAssertEqual(editor.string, "Check **this** instead.")
        try click(try await renderedCenter("Cancel", in: window), in: window)
        try await settle(window)
        XCTAssertNil(store.editingPrompt)
        XCTAssertEqual(store.draft, "Keep this draft")
        XCTAssertEqual(store.attachments.map(\.id), [audio.id])
    }
}
