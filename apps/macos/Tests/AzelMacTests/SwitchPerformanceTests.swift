import AppKit
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    /// Time a local chat switch through the first layout with the latest
    /// answer actually inside the viewport. A mounted view can be offscreen.
    func testSwitchingBackToLongChat() async throws {
        let fixture = try fixture(turns: 600)
        let store = fixture.store
        let chat = try XCTUnwrap(store.selected)
        let other = store.sessions[1]
        let state = try XCTUnwrap(store.threadStates[chat.id])
        let index = try XCTUnwrap(state.items.lastIndex { $0.role == .assistant })
        let marker = "Last paragraph of the newest answer."
        state.items[index].text += "\n\n" + marker
        store.updateDisplay()
        try await settle(fixture)

        func inView(_ view: NSView, in scroll: NSScrollView) -> Bool {
            if let line = view as? DocumentTextView, line.string == marker {
                return !line.isHiddenOrHasHiddenAncestor && line.convert(line.bounds, to: scroll).intersects(scroll.bounds)
            }
            return view.subviews.contains { inView($0, in: scroll) }
        }

        var times = Frames()
        var immediate = 0
        for _ in 0..<8 {
            store.selected = other
            store.updateDisplay()
            try await settle(fixture)
            let start = ContinuousClock.now
            store.selected = chat
            store.updateDisplay()
            flush(fixture)
            let scroll = try transcriptScroll(in: fixture)
            if inView(scroll.contentView, in: scroll) {
                immediate += 1
            } else {
                repeat {
                    guard ContinuousClock.now - start < .seconds(2) else { return XCTFail("Newest answer stayed outside the viewport") }
                    try await Task.sleep(for: .microseconds(8_333))
                    flush(fixture)
                } while !inView(scroll.contentView, in: scroll)
            }
            let elapsed = (ContinuousClock.now - start).components
            times.times.append(Double(elapsed.seconds) * 1e3 + Double(elapsed.attoseconds) / 1e15)
            try await Task.sleep(for: .milliseconds(150))
        }
        print("PERF latest answer in first layout \(immediate) of \(times.times.count)")
        times.report("return to latest answer")
    }
}
