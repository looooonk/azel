import AppKit
import Vision
import SwiftUI
import XCTest
@testable import AzelMac

/// Opt-in timings of whole-workspace updates. Run with `AZEL_PERF=1 swift test --filter WorkspacePerformanceTests`.
@MainActor
final class WorkspacePerformanceTests: XCTestCase {
    private struct Fixture {
        let store: DesktopStore
        let window: NSWindow
        let host: NSView
    }

    /// A fixture with a generated chat of `turns` turns, or `AZEL_PERF_TURNS` of them, eight messages each.
    private func fixture(turns: Int = Int(ProcessInfo.processInfo.environment["AZEL_PERF_TURNS"] ?? "") ?? 40,
                         chats: Int = 150) throws -> Fixture {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let prefs = DesktopPreferences(directory: directory)
        let store = DesktopStore()
        store.started = true
        // Without a runtime the model catalog would load forever, animating the composer's skeleton.
        store.catalogFailures = Set(Harness.allCases)
        for index in 0..<chats {
            let session = try XCTUnwrap(DesktopSession(["id": "chat-\(index)", "name": "Chat number \(index) about a topic",
                                                        "cwd": "/tmp", "updatedAt": 1_780_000_000 - index * 600],
                                                       harness: index.isMultiple(of: 3) ? .claude : .codex))
            store.sessionIndex[session.id] = session
        }
        store.rebuildSessions()
        let selected = store.sessions[0]
        store.selected = selected
        let state = ThreadViewState()
        state.items = Self.transcript(turns: turns)
        store.threadStates[selected.id] = state
        store.updateDisplay()
        let root = WorkspaceView().environment(store).environment(prefs).environment(DesktopNavigation())
        let frame = CGRect(x: -12_000, y: 0, width: 1180, height: 775)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        addTeardownBlock { window.orderOut(nil) }
        return Fixture(store: store, window: window, host: host)
    }

    static func transcript(turns: Int) -> [ChatMessage] {
        var items: [ChatMessage] = []
        for turn in 0..<turns {
            items.append(ChatMessage(id: "u\(turn)", role: .user, text: "Please look at item \(turn) and fix the **bug** in `module\(turn).swift`.", title: "You"))
            for call in 0..<6 {
                var tool = ChatMessage(id: "t\(turn)-\(call)", role: .tool, text: (0..<8).map { "output line \($0)" }.joined(separator: "\n"),
                                       title: "rg -n pattern\(call) Sources", toolKind: .command)
                tool.toolStatus = "completed"
                items.append(tool)
            }
            let reply = """
            ## Findings for item \(turn)

            The issue comes from a *stale* cache in `Store.swift`. I changed three things:

            1. The loader now **invalidates** entries when the file changes.
            2. The view reads the cached value once per update.
            3. Tests cover the [edge case](https://example.com/\(turn)).

            ```swift
            func load(_ id: Int) -> Value {
                cache[id] ?? compute(id)
            }
            ```

            Everything else stays the same, and the change is covered by `testLoaderInvalidates`.
            """
            items.append(ChatMessage(id: "a\(turn)", role: .assistant, text: reply, title: "Azel"))
            items.append(ChatMessage(id: "s\(turn)", role: .separator, text: "Took 42s", title: ""))
        }
        return items
    }

    private func flush(_ fixture: Fixture) {
        RunLoop.current.run(until: Date())
        fixture.host.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
    }

    private func settle(_ fixture: Fixture) async throws {
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(50))
            flush(fixture)
        }
    }

    private func measure(_ label: String, iterations: Int, _ fixture: Fixture, _ step: (Int) -> Void) -> Double {
        let start = ContinuousClock.now
        for index in 0..<iterations {
            step(index)
            flush(fixture)
        }
        let elapsed = ContinuousClock.now - start
        let milliseconds = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        print("PERF \(label): \(String(format: "%.2f", milliseconds / Double(iterations))) ms per update")
        return milliseconds
    }

    func testTypingInTheComposer() async throws {
        let fixture = try fixture()
        try await settle(fixture)
        _ = measure("typing", iterations: Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "120") ?? 120, fixture) { index in
            fixture.store.draft += index.isMultiple(of: 6) ? " " : "a"
        }
    }

    func testStreamingIntoTheLatestReply() async throws {
        let fixture = try fixture()
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        state.turnID = "live"
        state.items.append(ChatMessage(id: "u-live", role: .user, text: "Explain the change.", title: "You"))
        state.items.append(ChatMessage(id: "a-live", role: .assistant, text: "Here is", title: "Azel"))
        store.updateDisplay()
        try await settle(fixture)
        _ = measure("streaming", iterations: Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "120") ?? 120, fixture) { index in
            state.items[state.items.count - 1].text += index.isMultiple(of: 25) ? "\n\nNext paragraph" : " word\(index)"
            store.updateDisplay()
        }
    }

    /// Opening a tool's output, which lays out its text to size the pane, and drawing it.
    func testShowingALongToolOutput() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let line = "2026-12-08T10:00:00Z INFO build: compiled module number with a few warnings about unused values"
        for lines in [400, 4_000, 40_000] {
            // Output arrives bridged from the runtime's JSON.
            let json = try JSONSerialization.data(withJSONObject: [(0..<lines).map { "\(line) \($0)" }.joined(separator: "\n")])
            let output = try XCTUnwrap((JSONSerialization.jsonObject(with: json) as? [String])?.first)
            let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 800, height: 400), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            defer { window.orderOut(nil) }
            window.orderBack(nil)
            var opening = Frames(), drawing = Frames(), ending = Frames()
            let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
            window.contentView?.addSubview(pane)
            opening.time { pane.updateDocument(output) }
            drawing.time { pane.display() }
            if ProcessInfo.processInfo.environment["AZEL_PERF_IDLE"] == "1",
               let manager = pane.text.layoutManager, manager.backgroundLayoutEnabled {
                var idle = Frames()
                let start = ContinuousClock.now
                while manager.firstUnlaidCharacterIndex() < (output as NSString).length && ContinuousClock.now - start < .seconds(10) {
                    idle.time { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) }
                }
                print("PERF idle layout of \(output.utf8.count / 1000) KB: laid out \(manager.firstUnlaidCharacterIndex()) of \((output as NSString).length) in \(ContinuousClock.now - start)")
                idle.report("tool output \(output.utf8.count / 1000) KB: idle run loop slices")
            }
            // Native selection can request the entire glyph range up to the end.
            // ToolOutputPerformanceTests separately times painting the viewport.
            ending.time {
                pane.contentView.scroll(to: CGPoint(x: 0, y: pane.text.frame.height - pane.contentSize.height))
                pane.reflectScrolledClipView(pane.contentView)
                if let manager = pane.text.layoutManager, let container = pane.text.textContainer {
                    _ = manager.glyphRange(forBoundingRect: pane.text.visibleRect, in: container)
                }
            }
            opening.report("tool output \(output.utf8.count / 1000) KB: open")
            drawing.report("tool output \(output.utf8.count / 1000) KB: draw")
            ending.report("tool output \(output.utf8.count / 1000) KB: force full native layout")
        }
    }

    /// Expanding and collapsing a run of 150 tool calls in a running turn, as agents make on long tasks.
    func testExpandingALongRunOfToolCalls() async throws {
        keepProcessorWarmIfAsked()
        let fixture = try longRunOfToolCalls()
        try await settle(fixture)
        let title = try XCTUnwrap(visibleText(in: fixture.window).last { $0.0.contains("Ran commands") }?.1)
        try await toggle(fixture, at: title, times: Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "5") ?? 5,
                         label: "150 tool calls")
    }

    /// Showing and hiding one call's output in an expanded run of 150 tool calls.
    func testShowingOneCallsOutputInALongRunOfToolCalls() async throws {
        keepProcessorWarmIfAsked()
        let fixture = try longRunOfToolCalls()
        try await settle(fixture)
        let group = try XCTUnwrap(visibleText(in: fixture.window).last { $0.0.contains("Ran commands") }?.1)
        try clickTestWindow(fixture.window, at: group)
        try await settle(fixture)
        let call = try XCTUnwrap(visibleText(in: fixture.window).first { $0.0.contains("pattern2 ") }?.1)
        try await toggle(fixture, at: call, times: Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "5") ?? 5,
                         label: "one call's output")
    }

    /// A command's output streaming into the newest of 150 tool calls, then new calls starting after it, with the
    /// calls folded under their group and then shown.
    func testStreamingIntoALongRunOfToolCalls() async throws {
        keepProcessorWarmIfAsked()
        let fixture = try longRunOfToolCalls()
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        try await settle(fixture)
        let iterations = Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "120") ?? 120
        for shown in [false, true] {
            if shown {
                let group = try XCTUnwrap(visibleText(in: fixture.window).last { $0.0.contains("Ran commands") }?.1)
                try clickTestWindow(fixture.window, at: group)
                try await settle(fixture)
            }
            let label = shown ? "shown" : "folded"
            _ = measure("output into the newest of 150 \(label) calls", iterations: iterations, fixture) { index in
                state.items[state.items.count - 1].text += "\nstreamed line \(index)"
                store.updateDisplay()
            }
            _ = measure("new calls after 150 \(label) calls", iterations: iterations / 4, fixture) { index in
                var tool = ChatMessage(id: "t-new-\(label)-\(index)", role: .tool, text: "", title: "rg -n added\(index) Sources",
                                       toolKind: .command)
                tool.toolStatus = "inProgress"
                state.items.append(tool)
                store.updateDisplay()
            }
            try await settle(fixture)
        }
    }

    /// With `AZEL_PERF_WARM=1`, keeps a busy thread running until the test ends, so the processor stays at speed
    /// through pauses and timings show the work alone. After a pause, a click took four times as long.
    private func keepProcessorWarmIfAsked() {
        guard ProcessInfo.processInfo.environment["AZEL_PERF_WARM"] == "1" else { return }
        let warm = Thread { while !Thread.current.isCancelled {} }
        warm.qualityOfService = .userInteractive
        warm.start()
        addTeardownBlock { warm.cancel() }
    }

    /// A running turn of 150 tool calls, as agents make on long tasks.
    private func longRunOfToolCalls() throws -> Fixture {
        let fixture = try fixture()
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        state.turnID = "live"
        state.items.append(ChatMessage(id: "u-live", role: .user, text: "Check every module.", title: "You"))
        for call in 0..<150 {
            var tool = ChatMessage(id: "t-live-\(call)", role: .tool, text: (0..<40).map { "output line \($0) of call \(call)" }.joined(separator: "\n"),
                                   title: "rg -n pattern\(call) Sources/Module\(call)", toolKind: .command)
            tool.toolStatus = "completed"
            state.items.append(tool)
        }
        store.updateDisplay()
        return fixture
    }

    /// Clicks the disclosure at `point` open and closed `times` times, and times each click, the frame after it,
    /// and the animation frames after that.
    private func toggle(_ fixture: Fixture, at point: CGPoint, times: Int, label: String) async throws {
        var expand = Frames(), collapse = Frames(), following = Frames(), animating = Frames()
        for index in 0..<(2 * times) {
            // The click's own frame. Work it defers to the run loop, as laying out the rows near the viewport,
            // draws in the frame after it.
            @inline(never) func click() {
                try? clickTestWindow(fixture.window, at: point)
                fixture.host.layoutSubtreeIfNeeded()
                fixture.window.displayIfNeeded()
            }
            if index.isMultiple(of: 2) { expand.time(click) } else { collapse.time(click) }
            following.time { flush(fixture) }
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(8))
                animating.time { flush(fixture) }
            }
            try await settle(fixture)
        }
        expand.report("expand \(label)")
        collapse.report("collapse \(label)")
        following.report("expand and collapse \(label): the frame after the click")
        animating.report("expand and collapse \(label): animation frames")
    }

    func testSidebarHoverStateDoesNotTouchTranscript() async throws {
        let fixture = try fixture()
        try await settle(fixture)
        _ = measure("notice", iterations: 60, fixture) { index in
            fixture.store.notice = index.isMultiple(of: 2) ? "Something happened" : nil
        }
    }
}

extension WorkspacePerformanceTests {
    /// Set `AZEL_PERF_HISTORY` to a saved `thread/read` result to time opening that history.
    func testOpeningASavedHistory() async throws {
        guard let path = ProcessInfo.processInfo.environment["AZEL_PERF_HISTORY"] else { throw XCTSkip("No saved history") }
        let fixture = try fixture(turns: 1)
        try await settle(fixture)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var clock = ContinuousClock.now
        func lap(_ label: String) {
            let elapsed = ContinuousClock.now - clock
            print("PERF history \(label): \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms")
            clock = ContinuousClock.now
        }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSONObject)
        lap("decode")
        let raw = try XCTUnwrap(reply["thread"] as? JSONObject)
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        state.applyHistory(raw)
        lap("apply")
        store.updateDisplay()
        lap("display")
        flush(fixture)
        lap("first layout")
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(30)); flush(fixture) }
        clock = ContinuousClock.now
        for _ in 0..<5 { flush(fixture) }
        lap("idle flushes")
        print("PERF history messages: \(store.messages.count)")
    }
}

/// Frame timings of a long saved history: opening it, scrolling through it, and unfolding its work.
///
/// Set `AZEL_PERF_HISTORY` to a saved `thread/read` result. With `AZEL_PERF_LIVE=1`, its last turn runs,
/// so its work shows unfolded as it does while an agent works, and a reply streams into it.
extension WorkspacePerformanceTests {
    private struct Frames {
        var times: [Double] = []

        mutating func time(_ step: () -> Void) {
            let start = ContinuousClock.now
            step()
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        }

        func report(_ label: String) {
            guard !times.isEmpty else { return }
            let sorted = times.sorted()
            func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
            let over8 = times.filter { $0 > 8.3 }.count, over16 = times.filter { $0 > 16.7 }.count
            print(String(format: "PERF %@: %d frames, p50 %.2f ms, p95 %.2f ms, max %.2f ms, total %.0f ms, >8.3ms %d, >16.7ms %d",
                         label, times.count, percentile(0.5), percentile(0.95), sorted.last!, times.reduce(0, +), over8, over16))
            if ProcessInfo.processInfo.environment["AZEL_PERF_SLOW"] == "1" {
                let slow = times.enumerated().filter { $0.element > 16.7 }.map { String(format: "%d:%.0f", $0.offset, $0.element) }
                print("PERF \(label) slow frames: \(slow.joined(separator: " "))")
            }
        }
    }

    private func transcriptScroll(in fixture: Fixture) throws -> NSScrollView {
        func probes(_ view: NSView) -> [TranscriptScrollPosition.Probe] {
            (view as? TranscriptScrollPosition.Probe).map { [$0] } ?? view.subviews.flatMap(probes)
        }
        return try XCTUnwrap(probes(fixture.host).first?.enclosingScrollView)
    }

    /// Scrolls the transcript by `step` points a frame, as a trackpad does, and times each frame.
    private func scroll(_ fixture: Fixture, by step: CGFloat, frames: Int, label: String) throws {
        let scroll = try transcriptScroll(in: fixture)
        let clip = scroll.contentView
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        var timing = Frames()
        for _ in 0..<frames {
            timing.time {
                var target = clip.bounds
                target.origin.y += clip.isFlipped ? step : -step
                clip.scroll(to: clip.constrainBoundsRect(target).origin)
                scroll.reflectScrolledClipView(clip)
                center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                flush(fixture)
            }
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        flush(fixture)
        timing.report(label)
    }

    private func loadHistory(into fixture: Fixture) throws -> ThreadViewState {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["AZEL_PERF_HISTORY"])
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? JSONObject)
        let raw = try XCTUnwrap(reply["thread"] as? JSONObject)
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        var timing = Frames()
        // Not inlined, so a profile shows it on its own.
        @inline(never) func apply() { state.applyHistory(raw) }
        for _ in 0..<(ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "apply" ? 60 : 1) { timing.time(apply) }
        timing.report("long apply")
        if ProcessInfo.processInfo.environment["AZEL_PERF_LIVE"] == "1" {
            if state.items.last?.role == .separator { state.items.removeLast() }
            state.turnID = "live"
        }
        return state
    }

    /// Scrolls up from the end of the transcript, after a pause, `times` times, and times the first frames of each.
    ///
    /// The reader scrolls after a pause to read, so these frames run before the processor has sped up again.
    private func scrollFromTheEnd(_ fixture: Fixture, times: Int) async throws {
        let center = NotificationCenter.default
        let tail = Int(ProcessInfo.processInfo.environment["AZEL_PERF_TAIL"] ?? "1") ?? 1
        var first = Frames(), moving = Frames(), updating = Frames(), later = Array(repeating: Frames(), count: tail)
        for _ in 0..<times {
            fixture.store.sentCount += 1
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(30))
                flush(fixture)
            }
            let scroll = try transcriptScroll(in: fixture)
            let clip = scroll.contentView
            // Not inlined, so a profile shows each phase of the frame on its own.
            @inline(never) func step() {
                var target = clip.bounds
                target.origin.y += clip.isFlipped ? -40 : 40
                clip.scroll(to: clip.constrainBoundsRect(target).origin)
                scroll.reflectScrolledClipView(clip)
                center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            }
            @inline(never) func update() { flush(fixture) }
            center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            first.time {
                moving.time(step)
                updating.time(update)
            }
            for index in later.indices { later[index].time { step(); update() } }
            center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        first.report("first scroll frame")
        moving.report("first scroll frame: scroll")
        updating.report("first scroll frame: update")
        for index in later.indices { later[index].report("scroll frame \(index + 2)") }
    }

    /// Unfolds and folds the work under the label at `point` `times` times, and times each click, the frame
    /// after it, and the animation frames after that.
    private func toggleWork(_ fixture: Fixture, at point: CGPoint, times: Int) async throws {
        var unfold = Frames(), fold = Frames(), following = Frames(), animating = Frames()
        // The click's own frame. Work it defers to the run loop, as laying out the rows near the viewport,
        // draws in the frame after it.
        @inline(never) func click() {
            try? clickTestWindow(fixture.window, at: point)
            fixture.host.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
        }
        @inline(never) func frame() { flush(fixture) }
        for index in 0..<(2 * times) {
            if index.isMultiple(of: 2) { unfold.time(click) } else { fold.time(click) }
            following.time(frame)
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(8))
                animating.time(frame)
            }
            try await settle(fixture)
        }
        unfold.report("unfold work")
        fold.report("fold work")
        following.report("unfold and fold: the frame after the click")
        animating.report("unfold and fold: animation frames")
    }

    /// Switches to another chat and back `times` times, and times opening the long one again.
    private func reopen(_ fixture: Fixture, times: Int) async throws {
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected), other = store.sessions[1]
        var display = Frames(), layout = Frames(), next = Frames()
        for _ in 0..<times {
            store.selected = other
            store.updateDisplay()
            try await settle(fixture)
            store.selected = chat
            @inline(never) func show() { store.updateDisplay() }
            @inline(never) func place() { flush(fixture) }
            display.time(show)
            layout.time(place)
            // The frames after it, as the viewport is placed and the turns near it lay out.
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(8))
                next.time(place)
            }
        }
        display.report("reopen: display")
        layout.report("reopen: first layout")
        next.report("reopen: next frames")
    }

    /// Moves the pointer down the requests in view and back up `passes` times, and times the frame as it enters each.
    ///
    /// The pointer showing a request's actions enters and leaves its hover region, as the tracking area reports it.
    private func hoverMessages(_ fixture: Fixture, passes: Int) async throws {
        func regions(_ view: NSView) -> [MessageHoverRegion.Region] {
            (view as? MessageHoverRegion.Region).map { [$0] } ?? view.subviews.flatMap(regions)
        }
        let visible = try transcriptScroll(in: fixture).convert(try transcriptScroll(in: fixture).bounds, to: nil)
        let inView = regions(fixture.host).filter { visible.intersects($0.convert($0.bounds, to: nil)) }
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        XCTAssertGreaterThan(inView.count, 1, "No requests to hover")
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: fixture.window.windowNumber, context: nil,
                                                 eventNumber: 1, trackingNumber: 0, userData: nil))
        }
        let entered = try event(.mouseEntered), exited = try event(.mouseExited)
        var timing = Frames()
        var previous: MessageHoverRegion.Region?
        for pass in 0..<passes {
            for region in pass.isMultiple(of: 2) ? inView : inView.reversed() where region !== previous {
                try await Task.sleep(for: .milliseconds(16))
                timing.time {
                    previous?.mouseExited(with: exited)
                    region.mouseEntered(with: entered)
                    flush(fixture)
                }
                previous = region
            }
        }
        timing.report("long hover across \(inView.count) requests")
    }

    /// Narrows the window and widens it again a few points a frame, as dragging its edge does, and times each frame.
    private func resize(_ fixture: Fixture, frames: Int) {
        let window = fixture.window, start = window.frame
        var timing = Frames()
        for index in 0..<frames {
            // Down to 400 points narrower and back.
            let offset = CGFloat(index < frames / 2 ? index : frames - index) * 800 / CGFloat(frames)
            timing.time {
                window.setFrame(CGRect(x: start.minX, y: start.minY, width: start.width - offset, height: start.height), display: false)
                flush(fixture)
            }
        }
        window.setFrame(start, display: false)
        flush(fixture)
        timing.report("long resize")
    }

    func testScrollingALongHistory() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF_HISTORY"] != nil else { throw XCTSkip("No saved history") }
        keepProcessorWarmIfAsked()
        let fixture = try fixture(turns: 1)
        try await settle(fixture)
        let state = try loadHistory(into: fixture)
        let store = fixture.store
        if ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "open" {
            try await reopen(fixture, times: Int(ProcessInfo.processInfo.environment["AZEL_PERF_FRAMES"] ?? "20") ?? 20)
            return
        }
        if ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "hover" {
            store.updateDisplay()
            try await settle(fixture)
            // The requests near the top, where the turns are short.
            try scroll(fixture, by: -100_000, frames: 1, label: "jump to top")
            try await settle(fixture)
            try await hoverMessages(fixture, passes: Int(ProcessInfo.processInfo.environment["AZEL_PERF_FRAMES"] ?? "20") ?? 20)
            return
        }
        if ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "resize" {
            store.updateDisplay()
            try await settle(fixture)
            resize(fixture, frames: Int(ProcessInfo.processInfo.environment["AZEL_PERF_FRAMES"] ?? "200") ?? 200)
            return
        }
        var open = Frames()
        open.time { store.updateDisplay(); flush(fixture) }
        open.report("long open")
        try await settle(fixture)
        print("PERF long messages: \(store.messages.count), turns: \(store.turns.count)")
        reportFootprint("after opening")

        // Unfold the work of every finished turn on screen, as a reader does to look through it.
        if ProcessInfo.processInfo.environment["AZEL_PERF_LIVE"] != "1" {
            try scroll(fixture, by: -100_000, frames: 1, label: "jump to top")
            try await settle(fixture)
            // From the bottom up, so each unfolding leaves the labels above it in place. Window coordinates grow upward.
            let labels = try visibleText(in: fixture.window).filter { $0.0.contains("Worked for") }.sorted { $0.1.y < $1.1.y }
            reportFootprint("after reading the labels")
            if ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "unfold", let (_, point) = labels.last {
                try await toggleWork(fixture, at: point, times: Int(ProcessInfo.processInfo.environment["AZEL_PERF_FRAMES"] ?? "10") ?? 10)
                return
            }
            for (_, point) in labels {
                var unfold = Frames()
                unfold.time {
                    try? clickTestWindow(fixture.window, at: point)
                    flush(fixture)
                }
                unfold.report("long unfold work")
            }
            try await settle(fixture)
            reportFootprint("after unfolding")
        }
        let frames = Int(ProcessInfo.processInfo.environment["AZEL_PERF_FRAMES"] ?? "600") ?? 600
        if ProcessInfo.processInfo.environment["AZEL_PERF_MODE"] == "scroll-start" {
            try await scrollFromTheEnd(fixture, times: frames)
            return
        }
        print("PERF long document height: \(try transcriptScroll(in: fixture).documentView?.frame.height ?? 0)")
        try scroll(fixture, by: -40, frames: frames, label: "long scroll up")
        try await settle(fixture)
        try scroll(fixture, by: 40, frames: frames, label: "long scroll down")
        try await settle(fixture)
        reportFootprint("after scrolling down")
        try scroll(fixture, by: -400, frames: frames / 4, label: "long fling up")
        try await settle(fixture)
        reportFootprint("after flinging up")

        guard state.turnID != nil else { return }
        try await settle(fixture)
        store.sentCount += 1
        try await settle(fixture)
        state.items.append(ChatMessage(id: "a-live", role: .assistant, text: "Here is", title: "Azel"))
        store.updateDisplay()
        try await settle(fixture)
        var streaming = Frames()
        for index in 0..<(Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "120") ?? 120) {
            streaming.time {
                state.items[state.items.count - 1].text += index.isMultiple(of: 25) ? "\n\nNext paragraph" : " word\(index)"
                store.updateDisplay()
                flush(fixture)
            }
        }
        streaming.report("long streaming")
    }

    /// Prints the process's physical memory footprint, as Activity Monitor shows it.
    private func reportFootprint(_ label: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return print("PERF memory \(label): unavailable") }
        print("PERF memory \(label): \(String(format: "%.1f", Double(info.phys_footprint) / 1_048_576)) MB")
    }

    private func visibleText(in window: NSWindow) throws -> [(String, CGPoint)] {
        let host = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let result = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let point = CGPoint(x: host.bounds.minX + box.midX * host.bounds.width,
                                y: host.bounds.minY + (host.isFlipped ? 1 - box.midY : box.midY) * host.bounds.height)
            return (result.string, host.convert(point, to: nil))
        }
    }
}

extension WorkspacePerformanceTests {
    /// One render per runtime delta. Keep the main actor for the duration of the synchronous
    /// loop so the timer cannot change the number of renders between builds.
    func testRuntimeDeltasInLongChat() async throws {
        let fixture = try fixture(turns: 600)
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let state = try XCTUnwrap(store.threadStates[chat.id])
        state.turnID = "live"
        state.items.append(ChatMessage(id: "reply", role: .assistant, text: "Here is", title: "Azel"))
        store.updateDisplay()
        try await settle(fixture)
        reportFootprint("before runtime deltas")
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
        XCTAssertEqual(store.messages.last, state.items.last)
        XCTAssertTrue(store.messages.last?.text.hasSuffix(" word179") == true)
        model.report("runtime and display model")
        total.report("runtime through workspace flush")
        reportFootprint("after runtime deltas")
    }
}

extension WorkspacePerformanceTests {
    func testLargeFilePreview() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let text = String(repeating: "Record 0123456789: a line of output\r\n", count: 100_000)
        var load = Frames(), search = Frames()
        reportFootprint("before file preview")
        var source: PreviewSource!
        load.time { source = PreviewSource(text, ext: "txt", dark: false) }
        load.report("100k line preview")
        reportFootprint("with file preview")
        for query in ["Record", "missing", "line"] {
            var count = 0
            search.time {
                count = source.matchingLines(query).count
            }
            XCTAssertEqual(count, query == "missing" ? 0 : 100_000)
        }
        search.report("100k line preview search")
        reportFootprint("after file search")
    }
}

extension WorkspacePerformanceTests {
    /// Give the main queue a turn between scroll steps so deferred virtualization
    /// and layout run before timing the next step.
    func testPacedScrollAndSettledFootprint() async throws {
        let fixture = try fixture(turns: 600)
        for _ in 0..<4 { try await settle(fixture) }
        let scroll = try transcriptScroll(in: fixture)
        let clip = scroll.contentView
        let center = NotificationCenter.default
        reportFootprint("settled")
        let start = clip.bounds.minY
        var frames = Frames()
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        for _ in 0..<240 {
            let clock = ContinuousClock.now
            var target = clip.bounds
            target.origin.y += clip.isFlipped ? -52 : 52
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            flush(fixture)
            await Task.yield()
            flush(fixture)
            let elapsed = ContinuousClock.now - clock
            frames.times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            try await Task.sleep(until: clock + .milliseconds(8), clock: .continuous)
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(fixture)
        frames.report("paced scroll")
        XCTAssertGreaterThan(abs(start - clip.bounds.minY), 9_000)
        reportFootprint("after paced scroll")
    }
}

extension WorkspacePerformanceTests {
    func testRuntimeNotificationBurst() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let script = #"""
        import json, sys
        for line in sys.stdin:
            call = json.loads(line)
            packet = '{"method":"item/agentMessage/delta","params":{"itemId":"reply","turnId":"active","threadId":"test","delta":"word"}}\n'
            for i in range(150):
                sys.stdout.write(packet * 200)
            print(json.dumps({"id":call["id"],"result":{}}),flush=True)
        """#
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", script])
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "test"], harness: .codex))
        let state = ThreadViewState()
        state.turnID = "active"
        store.threadStates[session.id] = state
        store.selected = session
        var count = 0
        peer.onMessage = { packet, time in
            store.receive(packet, from: .codex, at: time)
            count += 1
        }
        try peer.launch()
        defer { peer.shutdown() }
        reportFootprint("before burst")
        let start = ContinuousClock.now
        _ = try await peer.request("burst")
        print("PERF received \(count) events in \(ContinuousClock.now - start)")
        XCTAssertEqual(count, 30_000)
        XCTAssertEqual(state.items.last?.text.utf8.count, 120_000)
        reportFootprint("after burst")
    }

    func testStylingLargeDraft() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let storage = NSTextStorage()
        let font = NSFont.systemFont(ofSize: 14)
        for chunk in ["A paragraph for the next review with some words in it. ", "A **strong** request with `code` and café.\n\n"] {
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: String(repeating: chunk, count: 500))
            var style = Frames()
            for _ in 0..<40 {
                storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "a")
                style.time {
                    var markup = ComposerMarkdown(storage: storage, font: font, ink: .labelColor)
                    markup.apply()
                }
            }
            style.report("style draft of \(storage.length) units")
        }
    }
}

extension WorkspacePerformanceTests {
    func testStreamingLongParagraph() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        var text = String(repeating: "A single paragraph with **markup** but no breaks. ", count: 2000)
        let start = ContinuousClock.now
        var bytes = 0
        for _ in 0..<300 {
            text.append(" next")
            bytes += TranscriptPresentation.assistantText(text, streaming: true).utf8.count
        }
        XCTAssertGreaterThan(bytes, 28_000_000)
        print("PERF present 300 updates to a long paragraph in \(ContinuousClock.now - start)")
    }
}
