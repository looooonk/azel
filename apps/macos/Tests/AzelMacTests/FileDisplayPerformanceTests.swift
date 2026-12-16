import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension WorkspacePerformanceTests {
    /// Exercise the same line selection and scroll view as a large local
    /// file opened from a chat, excluding disk and syntax highlighting.
    func testDisplayLinkedFileReading() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        _ = NSApplication.shared
        let count = 100_000
        let text = (0..<count).map { "Record \($0) — " + String(repeating: "field ", count: $0 % 20) }
            .joined(separator: "\n")
        let source = PreviewSource(text, ext: "txt", dark: true)
        let view = PreviewCode(source: source, diff: nil, split: false, target: count / 2, hunk: nil)
        let host = NSHostingView(rootView: view)
        let frame = CGRect(x: -12_000, y: 0, width: 540, height: 625)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func lines(in view: NSView) -> [DocumentTextView] {
            if let line = view as? DocumentTextView { return [line] }
            return view.subviews.flatMap { lines(in: $0) }
        }

        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        let initial = lines(in: host)
        let match = try XCTUnwrap(initial.first { $0.string.hasPrefix("Record 50000 ") })
        XCTAssertTrue(match.convert(match.bounds, to: host).intersects(host.bounds))
        let scroll = try XCTUnwrap(match.enclosingScrollView)
        let clip = scroll.contentView
        let start = clip.bounds.minY
        let center = NotificationCenter.default
        let steps = Int(env["AZEL_PERF_FILE_STEPS"] ?? "") ?? 240
        reportFootprint("before scrolling file")
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        try await sample(label: "reading", count: steps) { _ in
            let target = clip.bounds.offsetBy(dx: 0, dy: clip.isFlipped ? 52 : -52)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
            center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await Task.sleep(for: .milliseconds(200))
        let final = lines(in: host)
        XCTAssertGreaterThan(abs(clip.bounds.minY - start), 40 * CGFloat(steps))
        XCTAssertTrue(final.contains { $0.convert($0.bounds, to: host).intersects(host.bounds) })
        print("PERF file rows \(initial.count) at start, \(final.count) after scrolling")
        reportFootprint("after scrolling file")
    }
}
