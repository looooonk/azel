import AppKit
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    /// Let the runtime's actual coalescing timer run. Sample the visible
    /// text on an 8.33 ms clock, including time spent waiting for a flush.
    func testPacedReplyPresentation() async throws {
        let fixture = try fixture(turns: 600)
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let state = try XCTUnwrap(store.threadStates[chat.id])
        state.turnID = "live"
        state.items.append(ChatMessage(id: "reply", role: .assistant, text: "Streaming reply", title: "Azel"))
        store.updateDisplay()
        try await settle(fixture)
        try await settle(fixture)

        func reply(in view: NSView) -> DocumentTextView? {
            if let text = view as? DocumentTextView, text.string.hasPrefix("Streaming reply") { return text }
            for child in view.subviews {
                if let found = reply(in: child) { return found }
            }
            return nil
        }

        var text = try XCTUnwrap(reply(in: fixture.host))
        var sent: [ContinuousClock.Instant] = []
        var observed = 0
        var afterPause = Frames(), continuous = Frames()
        let interval = Duration.nanoseconds(8_333_333)
        let start = ContinuousClock.now
        let pauses = 12
        reportFootprint("before paced reply")
        // Twelve isolated packets at 100 ms intervals, then 180 deltas
        // at 60 Hz. Give the last packet another half second to appear.
        for tick in 0..<(pauses * 12 + 360 + 60) {
            try await Task.sleep(until: start + interval * tick, clock: .continuous)
            let streaming = tick - pauses * 12
            let deliver = streaming < 0 ? tick.isMultiple(of: 12) : streaming < 360 && streaming.isMultiple(of: 2)
            if deliver {
                let fields: JSONObject = ["threadId": chat.threadID, "itemId": "reply",
                                          "turnId": "live", "delta": " w\(sent.count)"]
                sent.append(.now)
                store.receive(["method": "item/agentMessage/delta", "params": fields], from: chat.harness)
            }
            await Task.yield()
            flush(fixture)
            if text.window == nil { text = try XCTUnwrap(reply(in: fixture.host)) }
            guard observed < sent.count, !text.visibleRect.isEmpty,
                  let last = text.string.split(separator: " ").last,
                  let index = Int(last.dropFirst()), index >= observed, index < sent.count else { continue }
            let shown = ContinuousClock.now
            while observed <= index {
                let elapsed = shown - sent[observed]
                let ms = Double(elapsed.components.seconds) * 1e3 + Double(elapsed.components.attoseconds) / 1e15
                if observed < pauses { afterPause.times.append(ms) }
                else { continuous.times.append(ms) }
                observed += 1
            }
        }
        XCTAssertEqual(observed, pauses + 180)
        XCTAssertEqual(text.string, state.items.last?.text)
        afterPause.report("visible after a pause")
        continuous.report("visible while streaming")
        reportFootprint("after paced reply")
        try await settle(fixture)
        try await settle(fixture)
        reportFootprint("settled after paced reply")
    }
}
