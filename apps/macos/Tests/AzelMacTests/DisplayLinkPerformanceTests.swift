import AppKit
import QuartzCore
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    func testDisplayLinkedReading() async throws {
        try await readOnDisplay(fixture(turns: 600), streaming: false)
    }

    func testDisplayLinkedReadingWhileStreaming() async throws {
        try await readOnDisplay(fixture(turns: 600), streaming: true)
    }

    /// Also exercise a slower pass through the same mix of formatted
    /// replies. Keep the 52-point fast scroll as a separate stress test.
    func testDisplayLinkedReadingAtTwelvePointsPerFrame() async throws {
        try await readOnDisplay(fixture(turns: 600), streaming: true, step: 12)
    }

    /// Visit hundreds of different turns, then reverse direction while the
    /// latest reply keeps growing. Watch for accumulating work or memory.
    func testDisplayLinkedRoundTrip() async throws {
        try await readOnDisplay(fixture(turns: 600), streaming: true, roundTrip: true)
    }

    /// Run the same 4,800 callbacks at a reading pace in both a deep
    /// conversation and a single task with thousands of live tool calls.
    func testDisplayLinkedRoundTripAtReadingSpeed() async throws {
        try await readOnDisplay(fixture(turns: 600), streaming: true, roundTrip: true, step: 12)
    }

    func testDisplayLinkedLongTaskRoundTrip() async throws {
        // Only the running turn shows every progress note. Concentrate
        // more of the same 5,600 calls there to leave room for both legs.
        let fixture = try longTaskFixture(notesPerTurn: [50, 50, 50, 250])
        try await readOnDisplay(fixture, streaming: true, roundTrip: true, step: 12)
    }

    /// Use a thread/read result with at least 12,480 points of history.
    /// AZEL_PERF_LIVE also exposes the final turn's work while scrolling.
    func testDisplayLinkedSavedHistory() async throws {
        try await readSavedHistory(roundTrip: false)
    }

    /// Use the same 4,800-step workload as the generated long chats. The
    /// imported conversation needs at least 28,800 points above the reply.
    func testDisplayLinkedSavedHistoryRoundTrip() async throws {
        try await readSavedHistory(roundTrip: true)
    }

    private func readSavedHistory(roundTrip: Bool) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF_HISTORY"] != nil else { throw XCTSkip("No saved history") }
        let fixture = try fixture(turns: 0)
        _ = try loadHistory(into: fixture)
        try await readOnDisplay(fixture, streaming: true, roundTrip: roundTrip, step: roundTrip ? 12 : 52)
    }

    func testDisplayLinkedLongTask() async throws {
        try await readOnDisplay(longTaskFixture(), streaming: true)
    }

    func testDisplayLinkedArticle() async throws {
        let fixture = try fixture(turns: 0)
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let state = try XCTUnwrap(store.threadStates[chat.id])
        let format = ProcessInfo.processInfo.environment["AZEL_PERF_BODY"] ?? "list"
        let text = FilePreviewTests.markdownRows(count: 4_000, format: format)
        state.items = [ChatMessage(id: "article", role: .assistant, text: text, title: "Azel")]
        store.updateDisplay()
        try await readOnDisplay(fixture, streaming: false)
    }

    func testDisplayLinkedTypingWhileStreaming() async throws {
        let fixture = try fixture(turns: 600)
        let store = fixture.store
        let chat = try startReply(fixture, text: "Streaming reply")
        try await settle(fixture)
        try await sample(label: "composing") { index in
            if index.isMultiple(of: 10) { store.draft.append("a") }
            if index.isMultiple(of: 2) {
                let fields: JSONObject = ["threadId": chat.threadID, "itemId": "reply", "turnId": "live",
                                          "delta": " word\(index)"]
                store.receive(["method": "item/agentMessage/delta", "params": fields], from: chat.harness)
            }
            fixture.host.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
        }
        try await settle(fixture)
        XCTAssertEqual(store.draft, String(repeating: "a", count: 24))
        XCTAssertTrue(store.messages.last?.text.hasSuffix(" word238") == true)
    }

    private func readOnDisplay(_ fixture: Fixture, streaming: Bool, roundTrip: Bool = false,
                               step: CGFloat = 52) async throws {
        let chat = streaming ? try startReply(fixture, text: "Findings") : nil
        try await settle(fixture)
        // Repeat in the same window, with one reply growing throughout,
        // to distinguish retained history from the cost of a first pass.
        let requested = Int(ProcessInfo.processInfo.environment["AZEL_PERF_ROUND_TRIPS"] ?? "") ?? 1
        let passes = roundTrip ? max(1, requested) : 1
        for pass in 0..<passes {
            try await readPass(fixture, chat: chat, step: step, roundTrip: roundTrip, pass: pass)
        }
    }

    private func readPass(_ fixture: Fixture, chat: DesktopSession?, step: CGFloat, roundTrip: Bool,
                          pass: Int) async throws {
        let store = fixture.store
        let scroll = try transcriptScroll(in: fixture)
        let clip = scroll.contentView
        let center = NotificationCenter.default
        let start = clip.bounds.minY
        let steps = roundTrip ? 4_800 : 240
        let offset = pass * steps
        var middle = start
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        try await sample(label: "reading", count: steps) { index in
            if roundTrip {
                if index == steps / 2 { middle = clip.bounds.minY }
                if index.isMultiple(of: 600) { self.reportFootprint("reading at step \(offset + index)") }
            }
            let returning = roundTrip && index >= steps / 2
            var target = clip.bounds
            target.origin.y += clip.isFlipped != returning ? -step : step
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            if let chat, index.isMultiple(of: 4) {
                let fields: JSONObject = ["threadId": chat.threadID, "itemId": "reply", "turnId": "live",
                                          "delta": " word\(offset + index)"]
                store.receive(["method": "item/agentMessage/delta", "params": fields], from: chat.harness)
            }
            fixture.host.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(fixture)
        let distance = step * CGFloat(roundTrip ? steps / 2 : steps)
        if roundTrip {
            XCTAssertGreaterThan(abs(start - middle), distance * 0.75)
            XCTAssertGreaterThan(abs(middle - clip.bounds.minY), distance * 0.75)
        } else {
            XCTAssertGreaterThan(abs(start - clip.bounds.minY), distance * 0.75)
        }
        if chat != nil { XCTAssertTrue(store.messages.last?.text.hasSuffix(" word\(offset + steps - 4)") == true) }
        reportFootprint("after display-linked reading")
    }

    /// Drive the real workspace from the main run loop at up to 120 Hz.
    /// Measure how often the app keeps up with the screen. The offscreen
    /// test window cannot measure when the compositor presents a frame.
    func sample(label: String, count: Int = 240, step: @escaping (Int) -> Void) async throws {
        let screens = NSScreen.screens
        let rate = min(120, screens.map(\.maximumFramesPerSecond).max() ?? 0)
        try XCTSkipIf(rate == 0, "No display refresh rate available")
        // A display link stops when its monitor disconnects. Prefer the
        // built-in panel when it can drive the same rate as an external one.
        let candidates = screens.filter { $0.maximumFramesPerSecond >= rate }
        let panel = candidates.first { screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return number.map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        }
        let screen = try XCTUnwrap(panel ?? candidates.first)
        try await sample(screen, rate: rate, count: 60, label: "idle") { _ in }
        try await sample(screen, rate: rate, count: count, label: label, step: step)
    }

    private func sample(_ screen: NSScreen, rate: Int, count: Int, label: String,
                        step: @escaping (Int) -> Void) async throws {
        let probe = DisplayProbe(count: count, rate: rate, step: step)
        let link = screen.displayLink(target: probe, selector: #selector(DisplayProbe.tick))
        defer { link.invalidate() }
        let hz = Float(rate)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        let deadline = ContinuousClock.now + .seconds(max(20, 3 * count / rate))
        while probe.intervals.count < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard probe.intervals.count == count else {
            XCTFail("Only received \(probe.intervals.count) of \(count) display link intervals")
            return
        }
        let sorted = probe.intervals.sorted()
        let elapsed = sorted.reduce(0, +) / 1_000
        let late = sorted.filter { $0 > 1_500 / Double(rate) }.count
        print(String(format: "PERF %@ display at %d Hz, %.1f callbacks/s, %d long intervals, %d skipped targets, p95 %.2f ms, max %.2f ms",
                     label, rate, Double(count) / elapsed, late, probe.skipped, sorted[(count - 1) * 95 / 100], sorted[count - 1]))
    }

    @MainActor private final class DisplayProbe: NSObject {
        let count: Int
        let rate: Int
        let step: (Int) -> Void
        private(set) var intervals: [Double] = []
        private(set) var skipped = 0
        private var previous: CFTimeInterval?
        private var lastTarget: CFTimeInterval?

        init(count: Int, rate: Int, step: @escaping (Int) -> Void) {
            self.count = count
            self.rate = rate
            self.step = step
        }

        @objc func tick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            if let previous, let lastTarget {
                intervals.append((now - previous) * 1_000)
                let periods = (link.targetTimestamp - lastTarget) * Double(rate)
                skipped += max(0, Int(periods.rounded()) - 1)
            }
            previous = now
            lastTarget = link.targetTimestamp
            if intervals.count < count {
                step(intervals.count)
            } else {
                link.invalidate()
            }
        }
    }
}
