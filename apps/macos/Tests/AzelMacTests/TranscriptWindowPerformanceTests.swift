import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    /// Measure the rows chosen as a reader crosses turn boundaries.
    /// Leave SwiftUI and the display's refresh interval out of this measurement.
    func testMovingAWindowOfTurns() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for count in [40, 600, 6_000] {
            let window = TranscriptWindow()
            window.viewportHeight = 600
            var layout = TranscriptWindow.Layout(width: 710, textSize: 15, typeface: .system, expandedTools: false)
            let turns = TranscriptTurn.partition(Self.transcript(turns: count), splittingAtRequests: true)
            let newest = try XCTUnwrap(turns.last?.id)
            var open = Frames(), scroll = Frames(), resize = Frames()
            var entries: [TranscriptSections.Entry] = []
            open.time { entries = window.entries(for: turns, in: layout) }
            for step in 0..<180 {
                let end = count - step % (count - 6)
                let visible = turns[(end - 6)..<end]
                window.move(near: Set(visible.map(\.id)), newest: newest, placed: [])
                scroll.time { entries = window.entries(for: turns, in: layout) }
                XCTAssertEqual(entries.compactMap { entry in
                    if case .turn(_, let turn) = entry { return turn.id }
                    return nil
                }, visible.map(\.id))
                for turn in visible {
                    window.record(.init(id: turn.id, revision: turn.revision, layout: layout, height: 410))
                }
            }
            for _ in 0..<60 {
                layout.width -= 4
                resize.time { entries = window.entries(for: turns, in: layout) }
            }
            XCTAssertFalse(entries.isEmpty)
            open.report("open window of \(count) turns")
            scroll.report("move window of \(count) turns")
            resize.report("resize window of \(count) turns")
        }
    }
}
