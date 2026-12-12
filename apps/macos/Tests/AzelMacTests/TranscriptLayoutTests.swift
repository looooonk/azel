import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testToolOutputThatTogglesTheScrollerKeepsTheTranscriptColumnInPlace() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let store = DesktopStore()
        let output = (1...12).map { "file-\($0)" }.joined(separator: "\n")
        var call = try XCTUnwrap(ChatMessage.fromItem(["id": "command", "type": "commandExecution", "command": "listing",
                                                       "aggregatedOutput": output, "status": "completed"]))
        // Keep the disclosure label distinct from the command in its output.
        call.rawCommand = "ls -1"
        store.messages = [call, ChatMessage(id: "reply", role: .assistant, text: "Marker sentence for alignment", title: "")]
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 300),
                            backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        // The Always scroll bar setting, or a connected mouse, gives the scroller its own lane.
        scroll.scrollerStyle = .legacy
        try await settle(window, 0.3)
        let scroller = try XCTUnwrap(scroll.verticalScroller)
        let resting = try await renderedCenter("Marker sentence", in: window)
        XCTAssertTrue(scroller.isHidden)

        let row = try await renderedCenter("listing", in: window, where: { $0.y > resting.y })
        let originalTop = scroll.contentView.bounds.minY
        try click(row, in: window)
        try await settle(window, 0.4)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertEqual(scroll.contentView.bounds.minY, originalTop, accuracy: 1, "Opening output moved the command")
        // The output opens below the clicked row and pushes the reply out of view.
        let opened = try await renderedCenter("listing", in: window)
        XCTAssertEqual(opened.x, row.x, accuracy: 2)
        XCTAssertEqual(opened.y, row.y, accuracy: 2)

        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await settle(window)
        try click(try await renderedCenter("listing", in: window), in: window)
        try await settle(window, 0.4)
        XCTAssertTrue(scroller.isHidden)
        let closed = try await renderedCenter("Marker sentence", in: window)
        XCTAssertEqual(closed.x, resting.x, accuracy: 2)
    }
}

final class TranscriptColumnTests: XCTestCase {
    func testColumnCentersUnderTheComposerWithoutReachingUnderTheScroller() {
        let wide = TranscriptColumn(viewport: 900, gutter: 17)
        XCTAssertEqual(wide.width, 784)
        XCTAssertEqual(wide.leading, 58, "Centered in the whole viewport, like the composer.")

        let snug = TranscriptColumn(viewport: 810, gutter: 17)
        XCTAssertEqual(snug.width, 784)
        XCTAssertEqual(snug.leading + snug.width, 793, "Pushed left just enough to clear the scroller.")

        let narrow = TranscriptColumn(viewport: 600, gutter: 17)
        XCTAssertEqual(narrow.width, 583)
        XCTAssertEqual(narrow.leading, 0)

        let overlay = TranscriptColumn(viewport: 600, gutter: 0)
        XCTAssertEqual(overlay.width, 600)
        XCTAssertEqual(overlay.leading, 0)
    }
}

extension FilePreviewTests {
    func testCollapsingToolGroupNeverDrawsOverTheReplyBelow() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let calls = try (1...6).map { index in
            try XCTUnwrap(ChatMessage.fromItem(["id": "call-\(index)", "type": "commandExecution", "command": "step\(index)",
                                                "aggregatedOutput": "", "status": "completed"]))
        }
        let reply = ChatMessage(id: "reply", role: .assistant, text: "Marker sentence for alignment", title: "")
        let rows = VStack(alignment: .leading, spacing: 18) { TranscriptRows(messages: calls + [reply], cwd: "/tmp") }
            .padding(16).environment(prefs).environment(\.desktopMotion, .linear(duration: 2))
        let window = window(rows, size: CGSize(width: 600, height: 400))
        defer { window.orderOut(nil) }
        let expanded = try await renderedCenter("Marker sentence", in: window)
        XCTAssertNotNil(try visibleText(in: window).first { $0.0.contains("step6") })

        try click(try center("Ran commands", in: window), in: window)
        try await settle(window, 1)
        let text = try visibleText(in: window, snapshot: "tool-group-collapsing")
        let marker = try XCTUnwrap(text.first { $0.0.contains("Marker sentence") }?.1)
        XCTAssertGreaterThan(marker.y, expanded.y + 20, "The reply is moving up.")
        // Window coordinates grow upward. Any step still visible stays above the reply.
        for (label, point) in text where label.contains("step") {
            XCTAssertGreaterThan(point.y, marker.y + 12, "\(label) overlaps the reply")
        }
    }

    func testToolOutputOpensAndClosesDownwardAtItsFullWidth() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = true
        let output = (1...12).map { "file-\($0)" }.joined(separator: "\n")
        let call = try XCTUnwrap(ChatMessage.fromItem(["id": "command", "type": "commandExecution", "command": "listing",
                                                       "aggregatedOutput": output, "status": "completed"]))
        let window = window(ToolGroup(calls: [call], cwd: "/tmp").padding(16).environment(prefs)
            .environment(\.desktopMotion, .linear(duration: 3)), size: CGSize(width: 600, height: 400))
        defer { window.orderOut(nil) }
        let row = try await renderedCenter("listing", in: window)
        let host = try XCTUnwrap(window.contentView)
        let local = host.convert(row, from: nil)
        let below = (host.isFlipped ? local.y : host.bounds.height - local.y) + 12
        // Everything drawn below the clicked row, in top-down points.
        func drawn() throws -> CGRect {
            let image = try bitmap(in: window)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            let canvas = image.colorAt(x: image.pixelsWide - 1, y: image.pixelsHigh - 1)
            var bounds = CGRect.null
            for y in stride(from: Int(below * scale), to: image.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: image.pixelsWide, by: 2) where image.colorAt(x: x, y: y) != canvas {
                    bounds = bounds.union(CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1, height: 1))
                }
            }
            return bounds
        }

        try click(row, in: window)
        try await settle(window, 1)
        let opening = try drawn()
        try await settle(window, 2.5)
        let open = try drawn()
        XCTAssertGreaterThan(open.width, 500)
        XCTAssertGreaterThan(open.height, 150)
        XCTAssertLessThan(opening.maxY, open.maxY - 40, "The output is still opening.")
        XCTAssertEqual(opening.minX, open.minX, accuracy: 2)
        XCTAssertEqual(opening.maxX, open.maxX, accuracy: 2, "The output opened sideways.")

        try click(row, in: window)
        try await settle(window, 1)
        let closing = try drawn()
        XCTAssertLessThan(closing.maxY, open.maxY - 40, "The output is closing.")
        XCTAssertGreaterThan(closing.height, 40, "The output is still closing.")
        XCTAssertEqual(closing.minX, open.minX, accuracy: 2)
        XCTAssertEqual(closing.maxX, open.maxX, accuracy: 2, "The output closed sideways.")
    }
}

extension FilePreviewTests {
    func testFinishingATurnKeepsTheReplyBeingReadInPlace() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        var items = [ChatMessage(id: "user", role: .user, text: "Explain everything.", title: "You")]
        for call in 0..<6 {
            var tool = ChatMessage(id: "tool-\(call)", role: .tool, text: "output", title: "rg pattern\(call)", toolKind: .command)
            tool.toolStatus = "completed"
            items.append(tool)
            if call == 2 {
                items.append(ChatMessage(id: "note", role: .assistant, text: "I found the loader.\n\nNext I will check its callers.", title: "Azel"))
            }
        }
        let reply = (0..<30).map { "Reply paragraph \($0) explains part of the change." }.joined(separator: "\n\n")
        items.append(ChatMessage(id: "reply", role: .assistant, text: reply, title: "Azel"))
        store.messages = items
        store.busy = true
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 600))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 400))
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window, 0.3)
        func paragraphs() -> [String: CGFloat] {
            var result: [String: CGFloat] = [:]
            for case let text as DocumentTextView in descendants(of: try! XCTUnwrap(window.contentView))
            where text.string.hasPrefix("Reply paragraph") {
                let frame = text.convert(text.bounds, to: nil)
                if frame.maxY > 0, frame.minY < 600 { result[text.string] = frame.minY }
            }
            return result
        }
        let reading = paragraphs()
        XCTAssertGreaterThan(reading.count, 5)

        // The tools and the progress note fold into "Worked for" above the reply.
        store.messages = items + [ChatMessage(id: "end", role: .separator, text: "Took 42s", title: "")]
        store.busy = false
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let drawn = paragraphs()
        try await settle(window, 0.3)
        let settled = paragraphs()
        for (text, y) in reading {
            XCTAssertEqual(try XCTUnwrap(drawn[text]), y, accuracy: 1.5, "first frame: " + text)
            XCTAssertEqual(try XCTUnwrap(settled[text]), y, accuracy: 1.5, text)
        }
    }

    func testOpeningAChatThatEndsInShortTurnsAfterALongOneShowsItsEnd() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        let answer = (0..<60).map { "Earlier paragraph \($0) of the answer." }.joined(separator: "\n\n")
        store.messages = [
            ChatMessage(id: "u0", role: .user, text: "Explain everything.", title: "You"),
            ChatMessage(id: "r0", role: .assistant, text: answer, title: "Azel"),
            ChatMessage(id: "end0", role: .separator, text: "Took 3s", title: ""),
            ChatMessage(id: "u1", role: .user, text: "Thanks.", title: "You"),
            ChatMessage(id: "r1", role: .assistant, text: "You're welcome.", title: "Azel"),
            ChatMessage(id: "end1", role: .separator, text: "Took 1s", title: ""),
            ChatMessage(id: "ask", role: .user, text: "One more thing.", title: "You"),
        ]
        store.busy = true
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 500))
        defer { window.orderOut(nil) }
        // Laid out at once, the long turn alone fills the viewport, and the rows after it stay estimates.
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle(window, 0.5)
        // The lazy stack estimates the short turns from the long one. Scrolled to that estimated end, it laid
        // out nothing there and left the transcript blank.
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        let ask = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? DocumentTextView }
            .first { $0.string == "One more thing." && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertTrue(clip.bounds.contains(ask.convert(ask.bounds, to: clip)))
        let gap = clip.isFlipped ? clip.documentRect.maxY - clip.bounds.maxY : clip.bounds.minY - clip.documentRect.minY
        XCTAssertEqual(gap, 0, accuracy: 1)
    }

    func testDraggingTheScrollerToTheEndShowsTheEnd() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        let answer = (0..<60).map { "Earlier paragraph \($0) of the answer." }.joined(separator: "\n\n")
        store.messages = [
            ChatMessage(id: "u0", role: .user, text: "Explain everything.", title: "You"),
            ChatMessage(id: "r0", role: .assistant, text: answer, title: "Azel"),
            ChatMessage(id: "end0", role: .separator, text: "Took 3s", title: ""),
            ChatMessage(id: "u1", role: .user, text: "Thanks.", title: "You"),
            ChatMessage(id: "r1", role: .assistant, text: "You're welcome.", title: "Azel"),
            ChatMessage(id: "end1", role: .separator, text: "Took 1s", title: ""),
            ChatMessage(id: "ask", role: .user, text: "One more thing.", title: "You"),
        ]
        store.busy = true
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 500))
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle(window, 0.5)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func drag(to fraction: CGFloat) {
            let y = (clip.documentRect.height - clip.bounds.height) * fraction
            clip.scroll(to: CGPoint(x: 0, y: clip.isFlipped ? y : clip.documentRect.height - clip.bounds.height - y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        drag(to: 0)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window, 0.3)
        // The knob jumps across the long turn to the estimated end of the rows SwiftUI has yet to lay out.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for fraction in [0.3, 0.6, 0.9, 1] {
            drag(to: fraction)
            try await settle(window, 0.03)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window, 0.3)
        let ask = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? DocumentTextView }
            .first { $0.string == "One more thing." && !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertTrue(ask.map { clip.bounds.contains($0.convert($0.bounds, to: clip)) } == true)
    }

    func testDraggingASubagentsScrollerToTheEndShowsTheEnd() async throws {
        let answer = (0..<60).map { "Earlier paragraph \($0) of the answer." }.joined(separator: "\n\n")
        let messages = [
            ChatMessage(id: "u0", role: .user, text: "Explain everything.", title: "You"),
            ChatMessage(id: "r0", role: .assistant, text: answer, title: "Azel"),
            ChatMessage(id: "end0", role: .separator, text: "Took 3s", title: ""),
            ChatMessage(id: "u1", role: .user, text: "Thanks.", title: "You"),
            ChatMessage(id: "r1", role: .assistant, text: "You're welcome.", title: "Azel"),
            ChatMessage(id: "end1", role: .separator, text: "Took 1s", title: ""),
            ChatMessage(id: "ask", role: .user, text: "One more thing.", title: "You"),
        ]
        let agent = DesktopAgent(id: "agent", status: "completed", summary: "Review the loader.")
        let view = SubagentTranscript(agent: agent, turns: TranscriptTurn.partition(messages, splittingAtRequests: true),
                                       cwd: "/", error: nil)
        let prefs = DesktopPreferences(directory: try directory())
        let window = window(view.environment(DesktopStore()).environment(prefs), size: CGSize(width: 420, height: 500))
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle(window, 0.5)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        // The knob jumps across the long reply to the estimated end of the turns SwiftUI has yet to lay out.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for fraction in [0.3, 0.6, 0.9, 1] {
            let y = (clip.documentRect.height - clip.bounds.height) * fraction
            clip.scroll(to: CGPoint(x: 0, y: clip.isFlipped ? y : clip.documentRect.height - clip.bounds.height - y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(window, 0.1)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window, 0.3)
        let ask = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? DocumentTextView }
            .first { $0.string == "One more thing." && !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertTrue(ask.map { clip.bounds.contains($0.convert($0.bounds, to: clip)) } == true)
    }

    func testScrollingWithinASubagentsLongTaskKeepsItsPlace() async throws {
        let task = (0..<80).map { "Line \($0) of the task the subagent was given." }.joined(separator: "\n")
        let agent = DesktopAgent(id: "agent", status: "completed", summary: task)
        let messages = [ChatMessage(id: "r0", role: .assistant, text: "Reviewed it.", title: "Azel")]
        let prefs = DesktopPreferences(directory: try directory())
        let view = SubagentTranscript(agent: agent, turns: TranscriptTurn.partition(messages, splittingAtRequests: true),
                                       cwd: "/", error: nil)
        let window = window(view.environment(DesktopStore()).environment(prefs), size: CGSize(width: 420, height: 300))
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle(window, 0.3)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        // The reply at the end gives the recovery rows to go back to.
        for y in [clip.documentRect.height - clip.bounds.height, 400] {
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            try await settle(window, 0.3)
        }
        XCTAssertEqual(clip.bounds.origin.y, 400, accuracy: 0.5)
    }

    func testGrowingTheComposerKeepsTheEndInView() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        store.messages = (0..<20).map { ChatMessage(id: "p\($0)", role: .assistant, text: "Paragraph \($0) of the answer.", title: "Azel") }
        let composer = ComposerStandIn()
        let window = window(VStack(spacing: 0) { TranscriptView(); composer }.environment(store).environment(prefs),
                            size: CGSize(width: 900, height: 500))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func gapBelowViewport() -> CGFloat {
            clip.isFlipped ? clip.documentRect.maxY - clip.bounds.maxY : clip.bounds.minY - clip.documentRect.minY
        }
        for height in [100.0, 140, 80] {
            composer.height.value = height
            // The frame drawn right after the composer grows, before anything the run loop schedules for later.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertEqual(gapBelowViewport(), 0, accuracy: 1, "\(height)")
            try await settle(window, 0.2)
        }
        // A reader scrolled up keeps the lines they were reading.
        clip.scroll(to: CGPoint(x: 0, y: 100))
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await settle(window, 0.2)
        let reading = clip.bounds.minY
        composer.height.value = 140
        try await settle(window, 0.2)
        XCTAssertEqual(clip.bounds.minY, reading, accuracy: 0.5)
    }

    func testFollowingTheEndDrawsEachNewRowAlreadyInView() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        var items = (0..<20).map { ChatMessage(id: "p\($0)", role: .assistant, text: "Earlier paragraph \($0) of the answer.", title: "Azel") }
        items.append(ChatMessage(id: "ask", role: .user, text: "Explain the loader.", title: "You"))
        store.messages = items
        store.busy = true
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 500))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let scroll = try XCTUnwrap(descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func gapBelowViewport() -> CGFloat {
            clip.isFlipped ? clip.documentRect.maxY - clip.bounds.maxY : clip.bounds.minY - clip.documentRect.minY
        }
        XCTAssertEqual(gapBelowViewport(), 0, accuracy: 1)
        var tool = ChatMessage(id: "tool", role: .tool, text: "", title: "rg -n loader Sources", toolKind: .command)
        tool.toolStatus = "inProgress"
        let rows = [
            tool,
            ChatMessage(id: "note", role: .assistant, text: "I'll check its callers next.", title: "Azel"),
            ChatMessage(id: "reply", role: .assistant, text: "The loader reads each entry once.", title: "Azel"),
        ]
        for row in rows {
            items.append(row)
            store.messages = items
            // The frame drawn right after the update, before anything the run loop schedules for later.
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertEqual(gapBelowViewport(), 0, accuracy: 1, row.id)
            try await settle(window)
        }
    }
}

extension FilePreviewTests {
    func testFoldingARowAtTheEndOfTheConversationKeepsItUnderThePointer() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        var items = WorkspacePerformanceTests.transcript(turns: 2)
        items.append(ChatMessage(id: "user", role: .user, text: "Explain the loader.", title: "You"))
        for call in 0..<4 {
            var tool = ChatMessage(id: "tool-\(call)", role: .tool, text: (0..<6).map { "line \($0)" }.joined(separator: "\n"),
                                   title: "rg pattern\(call) Sources", toolKind: .command)
            tool.toolStatus = "completed"
            items.append(tool)
            if call == 1 { items.append(ChatMessage(id: "note", role: .assistant, text: "Next I will check its callers.", title: "Azel")) }
        }
        items.append(ChatMessage(id: "reply", role: .assistant, text: "The loader now invalidates entries.", title: "Azel"))
        items.append(ChatMessage(id: "end", role: .separator, text: "Took 42s", title: ""))
        store.messages = items
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 820, height: 600))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)

        // Both open below the row that was clicked, while the conversation sits at its end. Earlier turns
        // show the same labels, so the last turn's is the lowest, and after opening, the one nearest it.
        for header in ["Worked for", "Ran commands"] {
            let before = try XCTUnwrap(try visibleText(in: window, matching: header).map(\.1).min { $0.y < $1.y }, header)
            try click(before, in: window)
            try await settle(window, 0.5)
            let after = try XCTUnwrap(try visibleText(in: window, matching: header).map(\.1).min {
                abs($0.y - before.y) < abs($1.y - before.y)
            }, header)
            XCTAssertEqual(after.y, before.y, accuracy: 2, header)
        }
    }
}

extension FilePreviewTests {
    func testScrollingUpPastLongRequestsKeepsTheConversationInPlace() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        // Each request is cut to its first lines only once measured, so rows realized above the
        // viewport change height after the stack has placed them.
        store.messages = (0..<40).flatMap { turn -> [ChatMessage] in
            let request = (["Question \(turn) about the module."] + (0..<30).map { "- Requirement \($0) for turn \(turn)" })
            let reply = ["Reply \(turn) begins here."] + (0..<(turn.isMultiple(of: 2) ? 0 : 40)).map {
                "- **Item \($0)** of reply \(turn): a line that says what changed and why it matters here."
            }
            return [ChatMessage(id: "u\(turn)", role: .user, text: request.joined(separator: "\n"), title: "You"),
                    ChatMessage(id: "a\(turn)", role: .assistant, text: reply.joined(separator: "\n"), title: "Azel"),
                    ChatMessage(id: "s\(turn)", role: .separator, text: "Took 42s", title: "")]
        }
        let height: CGFloat = 700
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: height))
        defer { window.orderOut(nil) }
        try await settle(window, 0.8)
        let content = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func visible() -> [String: CGFloat] {
            var result: [String: CGFloat] = [:], repeated = Set<String>()
            for case let text as DocumentTextView in descendants(of: content) where !text.isHiddenOrHasHiddenAncestor {
                let frame = text.convert(text.bounds, to: nil)
                guard frame.maxY > 0, frame.minY < height, frame.height > 0 else { continue }
                if result.updateValue(frame.minY, forKey: text.string) != nil { repeated.insert(text.string) }
            }
            return result.filter { !repeated.contains($0.key) }
        }
        for step in 0..<12 {
            let before = visible()
            let start = clip.bounds.origin.y
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            clip.scroll(to: CGPoint(x: 0, y: start - 300))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            // Window coordinates grow upward, so scrolling up moves the text down by the same amount.
            let scrolled = clip.bounds.origin.y - start
            try await settle(window, 0.3)
            let after = visible()
            let kept = before.keys.filter { after[$0] != nil }
            XCTAssertFalse(kept.isEmpty, "step \(step): nothing stayed in view")
            for text in kept {
                XCTAssertEqual(try XCTUnwrap(after[text]) - (before[text] ?? 0), scrolled, accuracy: 1.5,
                               "step \(step): \(text.prefix(40))")
            }
        }
    }
}

extension FilePreviewTests {
    /// A lazy stack guessed the height of the rows it had yet to lay out from those it had, and guessed again as
    /// the reader scrolled, so the document grew and shrank under them and the scroller's knob left the pointer.
    func testTranscriptKeepsItsHeightWhereverTheReaderScrolls() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        // Turns of very different heights, which the lazy stack estimated from one another.
        store.messages = (0..<36).flatMap { turn -> [ChatMessage] in
            let items = [30, 2, 10][turn % 3]
            let reply = ["Reply \(turn) begins here."] + (0..<items).map { "- Item \($0) of reply \(turn) says what changed." }
            return [ChatMessage(id: "u\(turn)", role: .user, text: "Question \(turn)", title: "You"),
                    ChatMessage(id: "a\(turn)", role: .assistant, text: reply.joined(separator: "\n"), title: "Azel"),
                    ChatMessage(id: "s\(turn)", role: .separator, text: "Took 4s", title: "")]
        }
        let height: CGFloat = 700
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: height))
        defer { window.orderOut(nil) }
        try await settle(window, 0.8)
        let content = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func replies() -> Set<String> {
            Set(descendants(of: content).compactMap { ($0 as? DocumentTextView)?.string }.filter { $0.hasPrefix("Reply ") })
        }
        func shown() -> Set<String> {
            Set(descendants(of: content).compactMap { view -> String? in
                guard let text = view as? DocumentTextView, !text.isHiddenOrHasHiddenAncestor else { return nil }
                let frame = text.convert(text.bounds, to: nil)
                return frame.maxY > 0 && frame.minY < height && frame.height > 0 ? text.string : nil
            })
        }
        func read(at y: CGFloat) async throws {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            clip.scroll(to: CGPoint(x: 0, y: min(max(0, y), clip.documentRect.height - clip.bounds.height)))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.1)
        }
        XCTAssertTrue(replies().contains("Reply 35 begins here."))
        XCTAssertLessThan(replies().count, 15, "Turns far from the viewport lay out")

        // Landing among turns yet to lay out, as dragging the knob does, shows them.
        try await read(at: clip.documentRect.height / 2)
        XCTAssertFalse(shown().isEmpty)

        // The first pass over each turn replaces its estimate with its height.
        try await read(at: .infinity)
        while clip.bounds.minY > 0.5 { try await read(at: clip.bounds.minY - 600) }
        let measured = clip.documentRect.height
        for pass in [0.5, 1, 0.25, 0.75, 0] {
            try await read(at: pass * (measured - clip.bounds.height))
            XCTAssertEqual(clip.documentRect.height, measured, accuracy: 0.5, "at \(pass)")
            XCTAssertFalse(shown().isEmpty, "at \(pass)")
        }
    }
}

extension FilePreviewTests {
    /// A turn an agent worked on for hours folds thousands of rows. Laying them all out on unfolding froze the app.
    func testUnfoldingALongTasksWorkLaysOutTheRowsInViewAndHoldsRoomForTheRest() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        var items = [ChatMessage(id: "u", role: .user, text: "Work through the list.", title: "You")]
        for step in 0..<300 {
            var tool = ChatMessage(id: "t\(step)", role: .tool, text: "output", title: "rg step\(step) Sources", toolKind: .command)
            tool.toolStatus = "completed"
            items.append(tool)
            items.append(ChatMessage(id: "n\(step)", role: .assistant, text: "Note \(step) about the step.", title: "Azel"))
        }
        items.append(ChatMessage(id: "reply", role: .assistant, text: "Everything on the list is done.", title: "Azel"))
        items.append(ChatMessage(id: "end", role: .separator, text: "Took 3h 2m 1s", title: ""))
        store.messages = items
        let height: CGFloat = 600
        let window = window(TranscriptView().environment(store).environment(prefs).environment(\.desktopMotion, nil),
                            size: CGSize(width: 900, height: height))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let content = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: content).compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func notes() -> (laidOut: Int, shown: [String]) {
            let views = descendants(of: content).compactMap { $0 as? DocumentTextView }.filter { $0.string.hasPrefix("Note ") }
            let shown = views.filter { text in
                let frame = text.convert(text.bounds, to: nil)
                return !text.isHiddenOrHasHiddenAncestor && frame.maxY > 0 && frame.minY < height && frame.height > 0
            }
            return (views.count, shown.map(\.string))
        }
        XCTAssertEqual(notes().laidOut, 0)

        try click(try await renderedCenter("Worked for", in: window), in: window)
        drawFrame(window)
        XCTAssertTrue(notes().shown.contains("Note 0 about the step."), "\(notes().shown)")
        try await settle(window, 0.3)
        XCTAssertLessThan(notes().laidOut, 100, "Work far from the viewport lays out")

        // Landing in the middle of the work shows the notes there.
        for fraction: CGFloat in [0.5, 0.9] {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            let y = (clip.documentRect.height - clip.bounds.height) * fraction
            clip.scroll(to: CGPoint(x: 0, y: clip.isFlipped ? y : clip.documentRect.height - clip.bounds.height - y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.3)
            let shown = notes()
            XCTAssertFalse(shown.shown.isEmpty, "at \(fraction)")
            XCTAssertLessThan(shown.laidOut, 100, "at \(fraction)")
        }
    }
}

extension FilePreviewTests {
    /// An agent can run a hundred commands in a row. Laying out every row of their group took 90 ms to expand it.
    func testExpandingALongRunOfToolCallsLaysOutTheRowsInViewAndHoldsRoomForTheRest() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        func calls(_ steps: Range<Int>) -> [ChatMessage] {
            steps.map { step in
                var tool = ChatMessage(id: "t\(step)", role: .tool, text: "output", title: "rg step\(step) Sources", toolKind: .command)
                tool.toolStatus = "completed"
                return tool
            }
        }
        let items = [ChatMessage(id: "u", role: .user, text: "Search every module.", title: "You")] + calls(0..<200)
        store.messages = items
        let height: CGFloat = 600
        let window = window(TranscriptView().environment(store).environment(prefs).environment(\.desktopMotion, nil),
                            size: CGSize(width: 900, height: height))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let content = try XCTUnwrap(window.contentView)
        let probe = try XCTUnwrap(descendants(of: content).compactMap { $0 as? TranscriptScrollPosition.Probe }.first)
        let turnWindow = try XCTUnwrap(probe.turnWindow)
        let scroll = try XCTUnwrap(probe.enclosingScrollView)
        let clip = scroll.contentView
        func shownSteps() throws -> [Int] {
            try visibleText(in: window).compactMap { text, _ in
                (text.firstMatch(of: #/step(\d+)/#)?.1).flatMap { Int($0) }
            }
        }

        try click(try await renderedCenter("Ran commands", in: window), in: window)
        drawFrame(window)
        // Keep the first viewport reconciliation queued past the fold
        // animation, as when a synchronous layout stalls the main run loop.
        usleep(350_000)
        let unfolded = try shownSteps()
        XCTAssertTrue(unfolded.contains(1) && unfolded.contains(15),
                      "Visible steps \(unfolded) in \(clip.bounds) of \(clip.documentRect). First calls laid out \(turnWindow.isLaidOut("t0 calls"))")
        try await settle(window, 0.3)
        XCTAssertFalse(turnWindow.isLaidOut("t190 calls"), "Rows far from the viewport lay out")

        // Landing in the middle or at the end of the group shows the rows there.
        for (fraction, steps) in [(0.5, 60..<140), (1, 180..<200)] {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            let y = (clip.documentRect.height - clip.bounds.height) * fraction
            clip.scroll(to: CGPoint(x: 0, y: clip.isFlipped ? y : clip.documentRect.height - clip.bounds.height - y))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await settle(window, 0.3)
            let shown = try shownSteps()
            XCTAssertTrue(shown.contains(where: steps.contains), "at \(fraction): \(shown)")
        }
        XCTAssertFalse(turnWindow.isLaidOut("t0 calls"), "Rows far from the viewport stay laid out")

        // Calls that stream in after the rows in view lay out as they arrive.
        store.messages = items + calls(200..<205)
        drawFrame(window)
        XCTAssertTrue(turnWindow.isLaidOut("t200 calls"))
    }
}

/// A view below the transcript whose height a test changes, as typing a line grows the composer.
private struct ComposerStandIn: View {
    @Observable final class Height { var value: CGFloat = 80 }
    let height = Height()
    var body: some View { Color.gray.frame(height: height.value) }
}

extension FilePreviewTests {
    func testHistoryRefreshKeepsReaderAndLimitsNewRows() {
        let window = TranscriptWindow()
        window.viewportHeight = 600
        let layout = TranscriptWindow.Layout(width: 700, textSize: 15, typeface: .system, expandedTools: false)
        let turns = TranscriptTurn.partition(WorkspacePerformanceTests.transcript(turns: 300), splittingAtRequests: true)
        window.move(near: ["u0"], newest: "u0", placed: ["u0"])
        let spacers = window.standIns(for: turns, in: layout)
        XCTAssertNil(spacers[0])
        XCTAssertNil(spacers[299])
        XCTAssertGreaterThan(spacers.compactMap { $0 }.count, 280)
        window.move(near: ["u140", "u141"], newest: "u299", placed: Set(turns.map(\.id)))
        let moved = window.standIns(for: turns, in: layout)
        XCTAssertNil(moved[140])
        XCTAssertNil(moved[141])
        XCTAssertEqual(moved.compactMap { $0 }.count, 298)
    }
}

extension FilePreviewTests {
    func testOffscreenHeightHandlesWindowsAndMacLineEndings() {
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        let estimate = TranscriptEstimate(layout)
        func height(_ ending: String) -> CGFloat {
            let text = ["# Reply", "", "- one", "- two", "", "```", "sample", "output", "```"].joined(separator: ending)
            let reply = ChatMessage(id: "r", role: .assistant, text: text, title: "")
            return estimate.height(of: .init(TranscriptTurn.partition([reply])[0]))
        }
        XCTAssertEqual(height("\r\n"), height("\n"))
        XCTAssertEqual(height("\r"), height("\n"))
    }

    func testChangingAnOffscreenReplyInvalidatesItsMeasuredHeight() throws {
        let window = TranscriptWindow()
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        let request = ChatMessage(id: "u", role: .user, text: "Why?", title: "You")
        let reply = ChatMessage(id: "r", role: .assistant, text: "Initial details", title: "Azel")
        let turn = try XCTUnwrap(TranscriptTurn.partition([request, reply]).first)
        window.record(.init(id: turn.id, revision: turn.revision, layout: layout, height: 379))
        window.move(near: [], newest: turn.id, placed: [turn.id])
        XCTAssertEqual(window.standIns(for: [turn], in: layout)[0], 379)

        var final = reply
        final.text = String(repeating: "The completed reply is much longer.\n\n", count: 100)
        let ending = ChatMessage(id: "s", role: .separator, text: "Took 5s", title: "")
        let updated = TranscriptTurn.partition([request, final, ending], reusing: [turn])
        let newHeight = try XCTUnwrap(window.standIns(for: updated, in: layout)[0])
        XCTAssertGreaterThan(newHeight, 2_000)
        XCTAssertEqual(newHeight, TranscriptEstimate(layout).height(of: .init(updated[0])))
    }
}

extension FilePreviewTests {
    func testGrowingOffscreenCallsAndUnfoldedWorkDiscardStaleMeasurements() {
        let window = TranscriptWindow()
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        window.record(.init(id: "t0 calls", revision: nil, layout: layout, height: 72, rowCount: 2))
        XCTAssertEqual(window.height(ofCalls: "t0 calls", count: 2, in: layout), 72)
        XCTAssertEqual(window.height(ofCalls: "t0 calls", count: 10, in: layout), TranscriptEstimate.height(ofCalls: 10))

        var message = ChatMessage(id: "first", role: .assistant, text: "A short note.", title: "Azel")
        let revision = TranscriptTurn.Revision()
        window.record(.init(id: TranscriptWindow.workID("first"), revision: revision, layout: layout, height: 40))
        window.record(.init(id: "first", revision: revision, layout: layout, height: 360))
        XCTAssertEqual(window.height(ofWork: [message], revision: revision, in: layout), 40)
        message.text = String(repeating: "The completed note is longer.\n\n", count: 100)
        let expected = TranscriptEstimate(layout).height(of: .init(work: [message]))
        XCTAssertGreaterThan(expected, 2_000)
        XCTAssertEqual(window.height(ofWork: [message], revision: TranscriptTurn.Revision(), in: layout), expected)
    }
}
