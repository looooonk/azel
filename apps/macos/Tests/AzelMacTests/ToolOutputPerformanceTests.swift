import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ToolOutputPerformanceTests: XCTestCase {
    /// Force real viewport paints, independent of whether the window is on screen.
    func testDrawingAndAppendingToALargeLog() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        try measureLog()
    }

    func testDrawingAndAppendingToALargeUnicodeLog() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        try measureLog { $0.isMultiple(of: 500) ? " ✓ 名前 — 🐱" : "" }
        try measureLog { _ in " → ✓ Café" }
    }

    private func measureLog(suffix: (Int) -> String = { _ in "" }) throws {
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 800, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let pane = ToolOutputText.Pane(frame: CGRect(x: 0, y: 0, width: 700, height: 148))
        window.contentView?.addSubview(pane)
        var output = (0..<40_000).map { "step \($0) " + String(repeating: "x", count: 10 + $0 % 160) + suffix($0) }.joined(separator: "\n")
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
        let start = ContinuousClock.now
        pane.updateDocument(output)
        let opened = ContinuousClock.now
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let painted = ContinuousClock.now
        print("PERF log model \(opened - start), first paint \(painted - opened)")
        for fraction in [1.0, 0.2, 0.85, 0.5, 0.0] {
            let time = ContinuousClock.now
            pane.contentView.scroll(to: CGPoint(x: 0, y: (pane.text.frame.height - pane.contentSize.height) * fraction))
            pane.reflectScrolledClipView(pane.contentView)
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            print("PERF log jump and draw \(fraction) in \(ContinuousClock.now - time)")
        }
        var edits = Duration.zero
        for i in 0..<20 {
            output += "\nstep \(40_000 + i) updated"
            let time = ContinuousClock.now
            pane.updateDocument(output)
            edits += ContinuousClock.now - time
        }
        print("PERF log append average \(edits / 20)")
        XCTAssertEqual(pane.text.string, output)
    }
}
