import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class StreamingMathTests: XCTestCase {
    func testOnlyTheOpenExpressionWaitsForItsClosingDelimiter() {
        let before = #"Given \(u\) and \(v\),"#
        for (open, body, close) in [
            (#"\["#, #"\begin{aligned}a&=1\\[4pt]b&=2\end{aligned}"#, #"\]"#),
            (#"\("#, #"\sqrt{x_1^2+x_2^2}"#, #"\)"#),
            ("$$", #"\sum_{i=1}^n x_i"#, "$$"),
            ("$", #"\frac{1}{2}"#, "$"),
            (#"\begin{cases}"#, #"u & x>0\\ v & x<0"#, #"\end{cases}"#),
        ] {
            let partial = before + "\n\n" + open + body
            let whole = partial + close + " follows."
            XCTAssertEqual(TranscriptPresentation.assistantText(partial, streaming: true), before)
            XCTAssertEqual(TranscriptPresentation.assistantText(whole, streaming: true), whole)
            XCTAssertEqual(TranscriptPresentation.assistantText(partial, streaming: false), partial)
        }
    }

    func testCodeEscapesPricesAndFollowingParagraphsRemainVisible() {
        let examples = [
            #"A `\(literal` and more"#, "```swift\n\nprint(\"\\(x)\")", "~~~tex\n\\[",
            #"\\(escaped"#, #"\\[4pt]"#, #"\$$"#, "Costs $25 and $30", "Use $HOME",
            "Unmatched \\(\n\nNext paragraph", "Unmatched \\[\r\n\r\nNext paragraph",
            #"\("# + String(repeating: "x", count: 4200),
        ]
        for text in examples {
            XCTAssertEqual(TranscriptPresentation.assistantText(text, streaming: true), text)
        }
        XCTAssertEqual(TranscriptPresentation.assistantText("Before\n\n## \\(x", streaming: true), "Before")
    }
}

extension FilePreviewTests {
    func testResizingAnActiveReplyUsesItsNaturalHeightAndPreservesManualScroll() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        let paragraph = String(repeating: "Some words that wrap. ", count: 7)
        store.messages = (0..<18).map { ChatMessage(id: "r\($0)", role: .assistant, text: "Earlier text \($0)", title: "") }
        store.messages.append(ChatMessage(id: "reply", role: .assistant, text: paragraph, title: ""))
        store.busy = true
        let window = window(EmptyView(), size: CGSize(width: 435, height: 360))
        defer { window.orderOut(nil) }
        window.contentView = NSHostingView(rootView: TranscriptView().environment(store).environment(prefs))
        try await settle(window)
        let root = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: root).compactMap { $0 as? TranscriptScrollPosition.Probe }
            .first?.enclosingScrollView)
        let clip = scroll.contentView
        let narrow = clip.documentRect.height
        window.setContentSize(CGSize(width: 820, height: 360))
        try await settle(window)
        XCTAssertLessThan(clip.documentRect.height, narrow - 10)

        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: CGPoint(x: 0, y: 100))
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await settle(window)
        let reading = clip.bounds.minY
        for part in ["\n\n### Heading", "\n\n$$x_1 + x_2 = y$$", "\n\n" + paragraph] {
            store.messages[18].text += part
            try await settle(window)
            XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
        }
    }

    func testFollowingTracksLateDocumentGrowthInTheSameFrame() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        store.messages = (0..<20).map { ChatMessage(id: "r\($0)", role: .assistant, text: "Earlier text \($0)", title: "") }
        store.busy = true
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 600, height: 400))
        defer { window.orderOut(nil) }
        try await settle(window)
        let root = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: root).compactMap { $0 as? TranscriptScrollPosition.Probe }
            .first?.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        func gap() -> CGFloat {
            clip.isFlipped ? clip.documentRect.maxY - clip.bounds.maxY : clip.bounds.minY - clip.documentRect.minY
        }
        XCTAssertEqual(gap(), 0, accuracy: 1)
        // A horizontal scroller can add height after SwiftUI has placed the rows.
        // Inspect the same frame, before the queued reconciliation can run.
        let height = document.frame.height
        document.setFrameSize(CGSize(width: document.frame.width, height: height + 15))
        XCTAssertEqual(clip.documentRect.height, height + 15, accuracy: 1)
        XCTAssertEqual(gap(), 0, accuracy: 1)

        // Once a gesture starts, even a frame that arrives before the first
        // scroll event must leave the viewport under the reader's control.
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        let atStart = clip.bounds.minY
        document.setFrameSize(CGSize(width: document.frame.width, height: height + 30))
        XCTAssertEqual(clip.bounds.minY, atStart, accuracy: 1)
        clip.scroll(to: CGPoint(x: 0, y: clip.documentRect.midY - clip.bounds.height / 2))
        scroll.reflectScrolledClipView(clip)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        // Rows above the viewport can finish measuring after a drag. AppKit
        // adjusts the clip origin to hold the text in place, so check the
        // actual line the reader sees after layout as well as the first frame.
        let line = "Earlier text 10"
        try await waitForPreviewLine(line, in: window)
        let row = try XCTUnwrap(visiblePreviewLine(line, in: root))
        let readingY = row.convert(row.bounds, to: root).minY
        let origin = clip.bounds.minY
        XCTAssertGreaterThan(gap(), 50)
        document.setFrameSize(CGSize(width: document.frame.width, height: document.frame.height + 15))
        XCTAssertEqual(clip.bounds.minY, origin, accuracy: 1)
        try await settle(window)
        let settled = try XCTUnwrap(visiblePreviewLine(line, in: root))
        XCTAssertEqual(settled.convert(settled.bounds, to: root).minY, readingY, accuracy: 1)
    }

    func testStreamingMixedMarkdownMovesForwardAndReleasesUnusedHeight() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        let store = DesktopStore()
        let state = ThreadViewState()
        state.turnID = "active"
        state.items = (0..<20).map { ChatMessage(id: "r\($0)", role: .assistant, text: "Earlier text \($0)", title: "") }
        state.items.append(ChatMessage(id: "reply", role: .assistant, text: "Starting", title: ""))
        store.busy = true
        store.displayTranscript(state, hiding: [])
        let window = window(TranscriptView().environment(store).environment(prefs), size: CGSize(width: 600, height: 400))
        defer { window.orderOut(nil) }
        try await settle(window)
        let root = try XCTUnwrap(window.contentView)
        let clip = try XCTUnwrap(descendants(of: root).compactMap { $0 as? TranscriptScrollPosition.Probe }
            .first?.enclosingScrollView?.contentView)
        var height = clip.documentRect.height
        let parts = [
            "\n\n#", " Result", "\n\n--", "-", "\n\n### ", "Proof", "\n\n\\",
            "[\n\\begin{aligned}\n", String(repeating: "x_1+", count: 40), "y&=z",
            "\\\\[4pt]\na&=b\n\\end{aligned}", "\n\\]", "\n\n## ", "Output",
            "\n\n```sh\necho done\n", "`", "``", "\n\n[Source](https://example.org/",
            String(repeating: "abc", count: 38), ")",
        ]
        for part in parts {
            state.appendDelta(part, at: state.items.count - 1)
            store.displayTranscript(state, hiding: [])
            drawFrame(window)
            let gap = clip.isFlipped ? clip.documentRect.maxY - clip.bounds.maxY : clip.bounds.minY - clip.documentRect.minY
            XCTAssertEqual(gap, 0, accuracy: 1, part)
            XCTAssertGreaterThanOrEqual(clip.documentRect.height, height - 0.5, part)
            height = clip.documentRect.height
        }
        // Keep the activity label in both measurements to isolate the
        // space reclaimed when the last link stops streaming.
        state.items.append(ChatMessage(id: "next", role: .assistant, text: "Next", title: ""))
        store.displayTranscript(state, hiding: [])
        drawFrame(window)
        state.items.removeLast()
        state.turnID = nil
        store.displayTranscript(state, hiding: [])
        drawFrame(window)
        XCTAssertLessThan(clip.documentRect.height, height - 10)
    }
}
