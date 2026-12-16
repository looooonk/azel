import AppKit
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    private var historyLength: Int {
        max(40, Int(ProcessInfo.processInfo.environment["AZEL_PERF_TURNS"] ?? "") ?? 600)
    }

    func startReply(_ fixture: Fixture, text: String) throws -> DesktopSession {
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let state = try XCTUnwrap(store.threadStates[chat.id])
        state.turnID = "live"
        state.items.append(ChatMessage(id: "reply", role: .assistant, text: text, title: "Azel"))
        store.updateDisplay()
        return chat
    }

    func testPacedScrollAndSettledFootprint() async throws {
        try await pacedScroll(fixture(turns: historyLength), streaming: false, label: "paced scroll")
    }

    func testScrollingWhileAReplyStreams() async throws {
        try await pacedScroll(fixture(turns: historyLength), streaming: true, label: "scroll while streaming")
    }

    /// A few requests can have far more tool calls than a long back-and-forth chat.
    /// Leave the last turn running so its progress notes and tool groups stay visible.
    func testScrollingDuringLongTask() async throws {
        try await pacedScroll(longTaskFixture(), streaming: true, label: "scroll during long task")
    }

    func longTaskFixture(notesPerTurn: [Int] = [100, 100, 100, 100]) throws -> Fixture {
        let fixture = try fixture(turns: 0)
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let state = try XCTUnwrap(store.threadStates[chat.id])
        var items: [ChatMessage] = []
        for (turn, notes) in notesPerTurn.enumerated() {
            items.append(ChatMessage(id: "u\(turn)", role: .user, text: "Review the project.", title: "You"))
            for step in 0..<notes {
                let key = "\(turn)-\(step)"
                for call in 0..<14 {
                    items.append(ChatMessage(id: "c\(key)-\(call)", role: .tool, text: "Done", title: "Check \(call)",
                                             toolKind: .command, toolStatus: "completed"))
                }
                let report = "The tests in `Module\(step)` pass. I’ll check the next set of changes. "
                items.append(ChatMessage(id: "a\(key)", role: .assistant, text: String(repeating: report, count: 4), title: "Azel"))
            }
            if turn + 1 < notesPerTurn.count {
                items.append(ChatMessage(id: "s\(turn)", role: .separator, text: "Took 1h", title: ""))
            }
        }
        state.items = items
        return fixture
    }

    /// Give the main queue a turn between steps so the measurement includes
    /// deferred viewport updates. Optionally grow a reply every fourth step.
    private func pacedScroll(_ fixture: Fixture, streaming: Bool, label: String) async throws {
        let store = fixture.store
        let chat = streaming ? try startReply(fixture, text: "Findings") : nil
        for _ in 0..<(streaming ? 1 : 4) { try await settle(fixture) }
        let scroll = try transcriptScroll(in: fixture)
        let clip = scroll.contentView
        let center = NotificationCenter.default
        let start = clip.bounds.minY
        reportFootprint(streaming ? "before reading during a turn" : "settled")
        var frames = Frames()
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for index in 0..<240 {
            let clock = ContinuousClock.now
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? -52 : 52
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            if let chat, index.isMultiple(of: 4) {
                let word = index.isMultiple(of: 28) ? "\n\nNext item" : " word\(index)"
                let fields: JSONObject = ["threadId": chat.threadID, "itemId": "reply",
                                          "turnId": "live", "delta": word]
                store.receive(["method": "item/agentMessage/delta", "params": fields], from: chat.harness)
                store.updateDisplay()
            }
            flush(fixture)
            await Task.yield()
            flush(fixture)
            let elapsed = ContinuousClock.now - clock
            frames.times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            try await Task.sleep(until: clock + .milliseconds(8), clock: .continuous)
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(fixture)
        frames.report(label)
        XCTAssertGreaterThan(abs(start - clip.bounds.minY), 9_000)
        if streaming { XCTAssertTrue(store.messages.last?.text.hasSuffix(" word236") == true) }
        reportFootprint(streaming ? "after reading during a turn" : "after paced scroll")
    }

    /// Park the reader halfway through a conversation and deliver another
    /// 180 deltas. The active reply should not disturb the reading position.
    func testStreamingWhileReadingOlderTurns() async throws {
        let fixture = try fixture(turns: historyLength)
        let chat = try startReply(fixture, text: "Findings")
        try await settle(fixture)
        let scroll = try transcriptScroll(in: fixture)
        let clip = scroll.contentView
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        var target = clip.bounds
        target.origin.y = clip.documentRect.midY
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(fixture)
        let start = clip.bounds.minY
        XCTAssertGreaterThan(start, 1_000)
        XCTAssertLessThan(start, clip.documentRect.maxY - 1_000)
        let frames = stream(fixture, chat: chat)
        try await settle(fixture)
        XCTAssertEqual(start, clip.bounds.minY, accuracy: 2)
        frames.total.report("offscreen reply, \(historyLength) turns")
    }

    /// One render per runtime delta. Keep the main actor for the duration
    /// of the loop so a timer cannot change the number of renders.
    func testRuntimeDeltasInLongChat() async throws {
        let fixture = try fixture(turns: historyLength)
        let chat = try startReply(fixture, text: "Here is")
        try await settle(fixture)
        reportFootprint("before runtime deltas")
        let frames = stream(fixture, chat: chat)
        frames.model.report("runtime and display model")
        frames.total.report("runtime through workspace flush")
        reportFootprint("after runtime deltas")
    }

    private func stream(_ fixture: Fixture, chat: DesktopSession) -> (model: Frames, total: Frames) {
        let store = fixture.store
        var model = Frames(), total = Frames()
        for index in 0..<180 {
            let fields: JSONObject = ["threadId": chat.threadID, "itemId": "reply", "turnId": "live",
                                      "delta": index.isMultiple(of: 25) ? "\n\nNext paragraph" : " word\(index)"]
            total.time {
                model.time {
                    store.receive(["method": "item/agentMessage/delta", "params": fields], from: chat.harness)
                    store.updateDisplay()
                }
                flush(fixture)
            }
        }
        XCTAssertEqual(store.messages.last, store.threadStates[chat.id]?.items.last)
        XCTAssertTrue(store.messages.last?.text.hasSuffix(" word179") == true)
        return (model, total)
    }
}
