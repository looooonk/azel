import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testStreamingAfterManyLinks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let references = (1...220).map { "Reference [number \($0)](https://example.com/item/\($0)) for **the next step**." }
        let document = env["AZEL_PERF_DOCUMENT"] == "file"
        var message = ChatMessage(id: "answer", role: .assistant, text: references.joined(separator: "\n\n"), title: "Azel")
        if document { message.text += "\n\n[My report](report.pdf)" }
        message.text += "\n\nLast step. "
        let store = DesktopStore()
        store.messages = [message]
        let view = TranscriptView().environment(store).environment(prefs)
        let window = window(view, size: CGSize(width: 840, height: 580))
        defer { window.orderOut(nil) }
        try await settle(window, 0.4)
        let host = try XCTUnwrap(window.contentView)
        var steps: [Double] = []
        func flush() {
            RunLoop.current.run(until: Date())
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let interval = Int(env["AZEL_PERF_LINK_INTERVAL"] ?? "") ?? 32
        var target = ContinuousClock.now
        var overruns = 0
        for _ in 0..<100 {
            let before = ContinuousClock.now
            message.text += "more "
            store.messages = [message]
            flush()
            let delta = (ContinuousClock.now - before).components
            steps.append(Double(delta.seconds) * 1e3 + Double(delta.attoseconds) / 1e15)
            target += .milliseconds(interval)
            if ContinuousClock.now > target { overruns += 1 }
            else { try await Task.sleep(until: target, tolerance: .zero, clock: .continuous) }
        }
        steps.sort()
        print("PERF linked reply, document \(document), 100 updates in \(steps.reduce(0, +)) ms, p50 \(steps[50]) ms, p95 \(steps[95]) ms")
        print("PERF missed \(overruns) of 100 deadlines at \(interval) ms")
        try await settle(window, 0.25)
        XCTAssertTrue(descendants(of: host).compactMap { $0 as? DocumentTextView }.contains { $0.string.hasPrefix("Last step.") && $0.string.hasSuffix("more") })
        if document { _ = try await renderedCenter("report.pdf", in: window) }
    }
}
