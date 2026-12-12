import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testOpeningLongMarkdown() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let count = max(2, Int(env["AZEL_PERF_ROWS"] ?? "") ?? 800)
        let file = env["AZEL_PERF_DOCUMENT"] == "file"
        let format = env["AZEL_PERF_BODY"] ?? "list"
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        let text = Self.markdownRows(count: count, format: format)
        let path = root.appendingPathComponent("guide.md")
        try text.write(to: path, atomically: true, encoding: .utf8)
        let store = DesktopStore()
        store.messages = [ChatMessage(id: "answer", role: .assistant, text: text, title: "Azel")]
        let view = Group {
            if file { FilePreview(file: PreviewFile(url: path), cwd: root.path) }
            else { TranscriptView().environment(store) }
        }.environment(prefs)
        let start = ContinuousClock.now
        let window = window(view, size: CGSize(width: 880, height: 600))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        let deadline = start + .seconds(15)
        let target = file ? "Requirement 1." : "Requirement \(count)."
        let opposite = file ? "Requirement \(count)." : "Requirement 1."
        func matches(_ needle: String) -> (DocumentTextView, Int)? {
            let rows = descendants(of: host).compactMap { $0 as? DocumentTextView }
            guard let view = rows.first(where: { $0.string.contains(needle) && !$0.visibleRect.isEmpty &&
                !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: host).intersects(host.bounds)
            }) else { return nil }
            return (view, rows.count)
        }
        while matches(target) == nil && ContinuousClock.now < deadline {
            try await settle(window, 0.005)
        }
        let (line, views) = try XCTUnwrap(matches(target), "Did not reveal \(target)")
        let label = file ? "file" : "reply"
        print("PERF open \(label) \(format) \(count) rows \(ContinuousClock.now - start), \(views) native views")
        var scroll = try XCTUnwrap(line.enclosingScrollView)
        while let parent = scroll.superview?.enclosingScrollView { scroll = parent }
        try await settle(window, 0.16)
        let jump = ContinuousClock.now
        let clip = scroll.contentView
        let delta: CGFloat = file == clip.isFlipped ? 10_000_000 : -10_000_000
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta)).origin)
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        while matches(opposite) == nil && ContinuousClock.now < jump + .seconds(4) {
            try await settle(window, 0.005)
        }
        if matches(opposite) == nil {
            let visible = descendants(of: host).compactMap { $0 as? DocumentTextView }.filter { !$0.visibleRect.isEmpty }
            print("PERF failed to reach \(opposite), clip \(clip.bounds), doc \(clip.documentRect), first \(String(describing: visible.first?.string)), last \(String(describing: visible.last?.string))")
        }
        let (_, after) = try XCTUnwrap(matches(opposite), "Did not reveal \(opposite)")
        print("PERF jump \(label) \(format) \(count) rows \(ContinuousClock.now - jump), \(after) native views")
    }

    static func markdownRows(count: Int, format: String) -> String {
        let lines = (1...count).map { "Requirement \($0). Check **all** results in `Store.swift`." }
        switch format {
        case "paragraphs": return lines.joined(separator: "\n\n")
        case "formulas":
            let body = lines.enumerated().map { index, line in
                line + (index.isMultiple(of: 90) ? " Compare $x^2$ in the [guide][docs]." : "")
            }
            return body.joined(separator: "\n\n") + "\n\n[docs]: ./Guide.md"
        case "prices":
            return lines.map { $0 + " Price $25." }.joined(separator: "\n\n") + "\n\n[docs]: ./Guide.md"
        case "commands":
            return lines.map { $0 + " Run `echo $HOME $SHELL`." }.joined(separator: "\n\n") + "\n\n[docs]: ./Guide.md"
        case "references": return "[Manual][docs]\n\n" + lines.joined(separator: "\n\n") + "\n\n[docs]: ./Guide.md"
        case "table": return "| Number | Requirement |\n|---|---|\n" + lines.enumerated().map { "| \($0.offset) | \($0.element) |" }.joined(separator: "\n")
        default: return lines.map { "- " + $0 }.joined(separator: "\n")
        }
    }
}
