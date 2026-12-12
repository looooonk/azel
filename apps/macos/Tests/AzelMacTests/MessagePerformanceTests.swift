import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testOpeningCollapsedRequests() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let count = Int(env["AZEL_PERF_ROWS"] ?? "") ?? 800
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let lines = (0..<count).map { "Requirement \($0). Check **all** results in \u{60}Store.swift\u{60}." }
        let input: String
        switch env["AZEL_PERF_BODY"] {
        case "paragraphs": input = lines.joined(separator: "\n\n")
        case "breaks": input = lines.joined(separator: "\n")
        case "table": input = "| Number | Requirement |\n|---|---|\n" + lines.enumerated().map { "| \($0.offset) | \($0.element) |" }.joined(separator: "\n")
        default: input = lines.map { "- " + $0 }.joined(separator: "\n")
        }
        let store = DesktopStore()
        store.messages = [ChatMessage(id: "u", role: .user, text: input, title: "You")]
        let view = TranscriptView().environment(store).environment(prefs)
        let start = ContinuousClock.now
        let window = window(view, size: CGSize(width: 880, height: 600))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        for _ in 0..<3 { try await settle(window, 0.001) }
        let rendered = ContinuousClock.now - start
        let views = descendants(of: host).compactMap { $0 as? DocumentTextView }
        print("PERF collapsed request \(count) rows in \(rendered), \(views.count) native text views")
        XCTAssertTrue(views.contains { $0.string.contains("Requirement 0") && !$0.visibleRect.isEmpty })
        _ = try await renderedCenter("Show more", in: window, snapshot: "collapsed-request")
    }
}
