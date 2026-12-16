import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testReusingACompletedTurnKeepsSelectionAndActionsWithTheirOwnMessage() async throws {
        let root = try directory()
        let region = TranscriptWindow()
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        // Repeated identical lines can make Vision merge the disclosure into the body text.
        let details = (1...20).map { "Detail number \($0)\n" }.joined()
        let turns = TranscriptTurn.partition([
            ChatMessage(id: "u0", role: .user, text: "First request\n" + details, title: ""),
            ChatMessage(id: "a0", role: .assistant, text: "First [guide](Report.pdf).\n\nShared line\n\n```swift\nlet first = 1\n```", title: ""),
            ChatMessage(id: "e0", role: .separator, text: "Took 3s", title: ""),
            ChatMessage(id: "u1", role: .user, text: "Second request", title: ""),
            ChatMessage(id: "a1", role: .assistant, text: "Second [guide](Changed.swift#L5).\n\nShared line\n\n```swift\nlet second = 2\n```", title: ""),
            ChatMessage(id: "e1", role: .separator, text: "Took 8s", title: "")
        ])
        var opened: [PreviewFile] = []
        func show(_ id: String) {
            region.move(near: [id], newest: "u1", placed: ["u0", "u1"])
        }
        show("u0")
        let view = VStack(alignment: .leading, spacing: TranscriptRows.turnSpacing) {
            TranscriptRows(turns: turns, cwd: root.path, layout: layout)
        }
        .environment(\.transcriptWindow, region)
        .environment(\.openTranscriptFile, { opened.append($0) })
        .environment(DesktopPreferences(directory: root))
        .popupHost()
        .environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 640, height: 1120), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func sharedLine() throws -> DocumentTextView {
            try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }.first { $0.string == "Shared line" })
        }

        try click(await renderedCenter("Show more", in: window), in: window)
        _ = try await renderedCenter("Report.pdf", in: window)
        func code(_ expected: String) throws -> DocumentTextView {
            try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }.first { $0.string == expected })
        }
        let oldCode = try code("let first = 1")
        let original = try sharedLine()
        let selection = try XCTUnwrap(original.selection)
        window.makeFirstResponder(original)
        original.selectAll(nil)
        XCTAssertGreaterThan(original.selectedRange().length, 0)

        try rightClickTestWindow(window, at: try await renderedCenter("Shared line", in: window))
        _ = try await renderedCenter("Copy message", in: window)
        show("u1")
        try await settle(window, 0.4)
        let replacement = try sharedLine()
        let newCode = try code("let second = 2")
        XCTAssertTrue(oldCode === newCode)
        XCTAssertTrue(newCode.selection === replacement.selection)
        XCTAssertTrue(original === replacement, "Exercise the reused native text view")
        XCTAssertFalse(replacement.selection === selection)
        XCTAssertEqual(replacement.selectedRange().length, 0)
        let labels = try visibleText(in: window, snapshot: "reuse-second").map(\.0).joined(separator: " ")
        XCTAssertTrue(labels.contains("Second request"), labels)
        for hidden in ["First", "Report.pdf", "Show more", "Show less", "Copy message"] {
            XCTAssertFalse(labels.contains(hidden), labels)
        }
        try click(await renderedCenter("guide", in: window), in: window)
        try await settle(window)
        XCTAssertEqual(opened, [PreviewFile(url: root.appendingPathComponent("Changed.swift"), line: 5)])

        show("u0")
        _ = try await renderedCenter("Show less", in: window, snapshot: "reuse-expanded")
        _ = try await renderedCenter("Report.pdf", in: window)
        XCTAssertEqual(try sharedLine().selectedRange().length, 0)

        // Return to the same request through a different recycled row,
        // collapse it there, then come back through the original row.
        show("u1")
        try await settle(window)
        region.move(near: ["u0", "u1"], newest: "u1", placed: ["u0", "u1"])
        try click(await renderedCenter("Show less", in: window), in: window)
        try await settle(window)
        XCTAssertEqual(region.disclosures[.request("u0")], false)
        show("u1")
        try await settle(window)
        show("u0")
        try await settle(window)
        try click(await renderedCenter("Show more", in: window, snapshot: "reuse-return"), in: window)
        _ = try await renderedCenter("Show less", in: window)
    }
}

extension FilePreviewTests {
    func testJumpIntoTheMiddleOfASpacerFindsOverlappingTurnsAndHoldsTheReader() throws {
        let spacing = TranscriptRows.turnSpacing
        var spacer = TranscriptSpacer()
        for index in 0..<6_000 {
            spacer.append("u\(index)", height: 100 - spacing, spacing: spacing)
        }
        let box = CGRect(x: 40, y: 100, width: 600, height: spacer.height)
        let frames = TranscriptFrames(spaces: [.slot("u0"): .init(frame: box, spacer: spacer)])
        let viewport = CGRect(x: 12, y: 400_150, width: 680, height: 102)
        let expected = CGRect(x: 40, y: 400_200, width: 600, height: 100 - spacing)
        XCTAssertEqual(frames.around(viewport), [
            .slot("u4000"): expected.offsetBy(dx: 0, dy: -100),
            .slot("u4001"): expected
        ])
        let reading = try XCTUnwrap(TranscriptReadingPosition(frames: frames, viewport: viewport))
        XCTAssertEqual(reading.id, .slot("u4001"))
        XCTAssertEqual(reading.delta(frames: frames, viewport: viewport), 0)
        let measured = TranscriptFrames(rows: [.slot("u4001"): expected.offsetBy(dx: 0, dy: -44)])
        XCTAssertEqual(reading.delta(frames: measured, viewport: viewport), -44)
        XCTAssertTrue(spacer.overlapping(90...95).isEmpty)
        XCTAssertEqual(spacer.overlapping(599_999...601_000).count, 0)
    }

    func testAdjustedLeadingSpacerMapsJumpsAndBookmarksToTheSameTurn() throws {
        var spacer = TranscriptSpacer()
        for index in 0..<100 { spacer.append("u\(index)", height: 90, spacing: 10) }
        for factor: CGFloat in [0.95, 1.05] {
            let box = CGRect(x: 0, y: 16, width: 600, height: spacer.height * factor)
            let frames = TranscriptFrames(spaces: [.slot("u0"): .init(frame: box, spacer: spacer)])
            let viewport = CGRect(x: 0, y: 16 + 8_425 * factor, width: 600, height: 25)
            let target = TranscriptReadingID.slot("u84")
            let found = frames.around(viewport)
            XCTAssertEqual(Set(found.keys), [target])
            let rect = try XCTUnwrap(found[target])
            XCTAssertEqual(rect.minY, 16 + 8_400 * factor, accuracy: 0.01)
            XCTAssertEqual(rect.height, 90 * factor, accuracy: 0.01)
            XCTAssertEqual(rect, frames[target])
            let reading = try XCTUnwrap(TranscriptReadingPosition(frames: frames, viewport: viewport))
            XCTAssertEqual(reading.id, target)
            XCTAssertEqual(reading.delta(frames: frames, viewport: viewport), 0)
        }
    }

    func testOnlySmallHeightCorrectionsCanUseSpaceAboveTheViewport() {
        func height(leading: CGFloat, held: CGFloat?) -> CGFloat {
            let column = TranscriptStack(spacing: 10, viewportHeight: 500) {
                Color.clear.layoutValue(key: TranscriptStack.Row.self, value: .spacer(leading))
                Color.clear.frame(height: 220)
                Color.clear.frame(height: 100)
                    .layoutValue(key: TranscriptStack.Row.self, value: held.map(TranscriptStack.Row.held) ?? .turn)
            }
            return NSHostingView(rootView: column.frame(width: 400)).fittingSize.height
        }
        XCTAssertEqual(height(leading: 1_000, held: nil), 1_340)
        XCTAssertEqual(height(leading: 1_000, held: 1_220), 1_320)
        XCTAssertEqual(height(leading: 1_000, held: 1_270), 1_370)
        XCTAssertEqual(height(leading: 100, held: 320), 440)
        XCTAssertEqual(height(leading: 20_000, held: 20_900), 20_340)
    }

    func testScrollingIntoAnOlderReplyKeepsBothEdgesAndSelectionReady() {
        let window = TranscriptWindow()
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        window.viewportHeight = 600
        func reserved(_ start: CGFloat, _ end: CGFloat, selected: Bool = false) -> CGFloat? {
            window.standIn(forMarkdown: "arriving", offset: start, opposite: end, estimated: 240,
                           count: 1, selected: selected, in: layout)
        }
        // First presentation covers the opening edge and an extra viewport.
        XCTAssertNil(reserved(800, 2_000))
        window.move(near: ["turn"], newest: "latest", placed: ["turn", "latest"],
                    bookmark: .init(id: "turn", offset: 420))
        XCTAssertEqual(reserved(800, 2_000), 240)
        XCTAssertNil(reserved(500, 2_000))
        XCTAssertNil(reserved(2_000, 500))
        XCTAssertNil(reserved(800, 2_000, selected: true))
        window.move(near: ["turn", "arriving"], newest: "latest", placed: ["turn", "latest"])
        XCTAssertNil(reserved(2_000, 2_000))
    }

    func testJumpIntoMarkdownSpacerKeepsNestedAnchorDuringReflow() throws {
        var spacer = TranscriptSpacer()
        spacer.append("start", height: 290, spacing: 10)
        spacer.append("middle", height: 330, spacing: 10)
        spacer.append("end", height: 300, spacing: 10)
        let box = CGRect(x: 0, y: 80, width: 510, height: spacer.height)
        let frames = TranscriptFrames(rows: [.slot("turn"): box], spaces: [.work("start"): .init(frame: box, spacer: spacer)])
        let viewport = CGRect(x: 0, y: 450, width: 510, height: 200)
        let reading = try XCTUnwrap(TranscriptReadingPosition(frames: frames, viewport: viewport))
        XCTAssertEqual(reading.id, .work("middle"))
        XCTAssertNil(frames[.slot("middle")])
        XCTAssertEqual(reading.delta(frames: frames, viewport: viewport), 0)
        let shifted = try XCTUnwrap(frames[reading.id]).offsetBy(dx: 0, dy: 26)
        let measured = TranscriptFrames(rows: [.work("middle"): shifted])
        XCTAssertEqual(reading.delta(frames: measured, viewport: viewport), 26)
    }

    func testStreamingWindowRechecksOlderEditsNewMeasurementsAndMoves() throws {
        let region = TranscriptWindow()
        var layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        var items = WorkspacePerformanceTests.transcript(turns: 60)
        items.append(ChatMessage(id: "live", role: .assistant, text: "A", title: ""))
        var turns = TranscriptTurn.partition(items)
        let ids = Set(turns.map(\.id))
        region.move(near: ["u59", "live"], newest: "live", placed: ids)
        func compare(file: StaticString = #filePath, line: UInt = #line) {
            let entries = region.entries(for: turns, in: layout)
            let heights = region.standIns(for: turns, in: layout)
            var expected: [String: CGFloat] = [:]
            for (turn, height) in zip(turns, heights) { expected[turn.id] = height }
            var hidden: [String: CGFloat] = [:]
            var visible: [TranscriptTurn] = []
            for entry in entries {
                switch entry {
                case .spacer(let space):
                    for slot in space.slots { hidden[slot.id] = slot.height }
                case .turn(_, let turn): visible.append(turn)
                }
            }
            XCTAssertEqual(hidden, expected, file: file, line: line)
            XCTAssertEqual(visible, turns.filter { expected[$0.id] == nil }, file: file, line: line)
        }
        compare()
        items[items.count - 1].text += " long response"
        turns = TranscriptTurn.partition(items, reusing: turns)
        compare()
        items[7].text += String(repeating: "\n\nAnother paragraph", count: 50)
        turns = TranscriptTurn.partition(items, reusing: turns)
        compare()
        region.record(.init(id: "u2", revision: turns[2].revision, layout: layout, height: 1728))
        compare()
        layout.width = 310
        compare()
        region.move(near: ["u20", "u21", "live"], newest: "live", placed: ids)
        compare()
        region.move(near: ["u20"], newest: "live", placed: ids)
        compare()
        items[items.count - 1].text += String(repeating: "\n\nOffscreen paragraph", count: 120)
        turns = TranscriptTurn.partition(items, reusing: turns)
        compare()
        region.record(.init(id: "u55", revision: turns[55].revision, layout: layout, height: 800))
        compare()
        region.move(near: ["u58", "u59", "live"], newest: "live", placed: ids)
        compare()
        items.append(ChatMessage(id: "end", role: .separator, text: "Took 9s", title: ""))
        turns = TranscriptTurn.partition(items, reusing: turns)
        compare()
    }
}

extension FilePreviewTests {
    func testRecycledProgressNotesKeepSelectionAndToolDisclosureLocal() async throws {
        let region = TranscriptWindow()
        let layout = TranscriptWindow.Layout(width: 640, textSize: 15, typeface: .system, expandedTools: false)
        let prefs = DesktopPreferences(directory: try directory())
        prefs.expandedTools = false
        let items = (0..<3).flatMap { index in
            [ChatMessage(id: "tool-\(index)", role: .tool, text: "Output", title: index == 0 ? "Build library" : "Run tests",
                         toolKind: .command, toolStatus: "completed"),
             ChatMessage(id: "note-\(index)", role: .assistant, text: "Progress \(index)", title: "Azel")]
        }
        let turns = TranscriptTurn.partition(items, splittingAtRequests: true)
        func show(_ index: Int) {
            region.move(near: ["tool-\(index)"], newest: "tool-2", placed: Set(turns.map(\.id)))
        }
        show(0)
        let root = VStack(alignment: .leading, spacing: TranscriptRows.turnSpacing) {
            TranscriptRows(turns: turns, cwd: "/tmp", layout: layout)
        }.environment(\.transcriptWindow, region).environment(prefs).environment(\.desktopMotion, nil)
        let panel = window(root, size: CGSize(width: 640, height: 600), acceptsKeys: true)
        defer { panel.orderOut(nil) }
        let host = try XCTUnwrap(panel.contentView)
        func note(_ index: Int) throws -> DocumentTextView {
            try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }.first { $0.string == "Progress \(index)" })
        }
        try click(try await renderedCenter("Ran a command", in: panel), in: panel)
        _ = try await renderedCenter("Build library", in: panel)
        let first = try note(0)
        let selection = try XCTUnwrap(first.selection)
        panel.makeFirstResponder(first)
        first.selectAll(nil)
        show(1)
        try await settle(panel)
        let second = try note(1)
        XCTAssertTrue(first === second)
        XCTAssertFalse(second.selection === selection)
        XCTAssertEqual(second.selectedRange().length, 0)
        let text = try visibleText(in: panel).map(\.0).joined(separator: " ")
        XCTAssertFalse(text.contains("Build library") || text.contains("Run tests"), text)
        show(0)
        _ = try await renderedCenter("Build library", in: panel)
    }
}

extension FilePreviewTests {
    func testReusedMessageClosesItsMoreMenuAndCanReopenIt() async throws {
        struct Row: View {
            let store: DesktopStore
            var body: some View {
                TranscriptResponse(message: store.messages[0], cwd: "/tmp", lastReply: true)
            }
        }
        let root = try directory()
        let store = DesktopStore()
        let first = ChatMessage(id: "first", role: .assistant, text: "First response", title: "")
        let second = ChatMessage(id: "second", role: .assistant, text: "Second response", title: "")
        store.messages = [first]
        let view = Row(store: store)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(DesktopPreferences(directory: root))
            .popupHost()
            .environment(\.desktopMotion, nil)
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }

        func openMenu(for message: ChatMessage) async throws {
            let host = try XCTUnwrap(window.contentView)
            let text = try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }
                .first { $0.string == message.text })
            let frame = text.convert(text.bounds, to: nil)
            // The third 23-point button below the reply, after Copy and Read aloud.
            try click(CGPoint(x: frame.minX + 62, y: frame.minY - 22), in: window)
            _ = try await renderedCenter("Copy Markdown", in: window)
        }

        try await settle(window)
        try await openMenu(for: first)
        for message in [second, first, second] {
            store.messages = [message]
            try await settle(window)
            let labels = try visibleText(in: window).map(\.0).joined(separator: " ")
            XCTAssertTrue(labels.contains(message.text), labels)
            XCTAssertFalse(labels.contains("Copy Markdown"), labels)
        }
        try await openMenu(for: second)
    }
}

extension FilePreviewTests {
    func testLiveScrollKeepsTextInPlaceAcrossChangesOfSpeedAndDirection() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        store.messages = (0..<60).flatMap { index in
            [
                ChatMessage(id: "u\(index)", role: .user, text: "Question \(index)", title: "You"),
                ChatMessage(id: "a\(index)", role: .assistant, text: "Reply \(index)", title: "Azel"),
                ChatMessage(id: "s\(index)", role: .separator, text: "Took 4s", title: "")
            ]
        }
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 900, height: 700))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        let host = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? TranscriptScrollPosition.Probe }.first?.enclosingScrollView)
        let clip = scroll.contentView
        func visible() -> [String: CGFloat] {
            var positions: [String: CGFloat] = [:]
            for case let text as DocumentTextView in descendants(of: host) where text.string.hasPrefix("Reply ") {
                let y = text.convert(text.bounds, to: clip).midY - clip.bounds.minY
                if y >= 0 && y < clip.bounds.height { positions[text.string] = y }
            }
            return positions
        }

        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        var before = visible()
        for (step, count) in [(52, 30), (245, 6), (-65, 12), (390, 4), (-280, 5), (40, 10)] {
            for _ in 0..<count {
                let offset = CGFloat(clip.isFlipped ? -step : step)
                let start = clip.bounds.minY
                clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: offset)).origin)
                scroll.reflectScrolledClipView(clip)
                center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                let scrolled = clip.bounds.minY - start
                try await settle(window, 0.02)
                let after = visible()
                XCTAssertGreaterThanOrEqual(after.count, 2)
                let retained = Set(before.keys).intersection(after.keys)
                XCTAssertFalse(retained.isEmpty)
                for id in retained {
                    XCTAssertEqual(try XCTUnwrap(after[id]), try XCTUnwrap(before[id]) - scrolled, accuracy: 1.5, id)
                }
                before = after
            }
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window)
        let settled = visible()
        XCTAssertEqual(Set(settled.keys), Set(before.keys))
        for (id, y) in before {
            XCTAssertEqual(try XCTUnwrap(settled[id]), y, accuracy: 1.5, id)
        }
    }
}

extension FilePreviewTests {
    func testScrollingBetweenNewMarkdownMeasurementsAndPlacementPreservesTheStep() async {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 320))
        let probe = TranscriptScrollPosition.Probe(frame: CGRect(x: 0, y: 0, width: 400, height: 2_400))
        scroll.documentView = probe
        // Let the probe attach its scroll observers.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        func measure(top: CGFloat, below: CGFloat) {
            let frames = TranscriptFrames(rows: [
                .work("reading"): CGRect(x: 0, y: top, width: 400, height: 1_400),
                .work("below"): CGRect(x: 0, y: top + 1_400, width: 400, height: below),
            ])
            probe.updateLayout(width: 400, frames: frames, turnEnded: false)
        }
        let clip = scroll.contentView
        func move(to y: CGFloat) {
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        measure(top: 200, below: 800)
        probe.layoutSubtreeIfNeeded()
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        defer { center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        move(to: 800)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)

        // AppKit gets the next input while SwiftUI is still placing the rows.
        measure(top: 200, below: 880)
        move(to: 690)
        probe.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 690, accuracy: 0.5)

        // Preserve both the reader's motion and the growth above it, even
        // if the scroll view already compensated for part of that growth.
        move(to: 800)
        measure(top: 290, below: 790)
        move(to: 910)
        probe.setFrameSize(CGSize(width: 400, height: 2_490))
        move(to: 940)
        probe.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 1_000, accuracy: 0.5)
    }
}
