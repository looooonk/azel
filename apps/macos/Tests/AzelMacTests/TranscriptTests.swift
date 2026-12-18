import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class TranscriptTests: XCTestCase {
    func testCodexCitationsLeaveLiteralMarkdownAndUnsupportedAddressesAlone() {
        let citation = #":codex-file-citation{path="reports/notes (v2).md"}"#
        let literal = [
            "`\(citation)`", "```\n\(citation)\n```", "[\(citation)](existing.md)",
            "\\\(citation)", ":codex-file-citation{purpose=output}", ":codex-file-citation{path=javascript:example}"
        ].joined(separator: "\n\n")
        XCTAssertEqual(TranscriptFileCitations.markdown(literal, cwd: "/tmp"), literal)
        let result = TranscriptFileCitations.markdown(literal + "\n\nSee " + citation, cwd: "/tmp")
        XCTAssertTrue(result.hasPrefix(literal + "\n\nSee ["))
        XCTAssertTrue(result.hasSuffix("](<file:///tmp/reports/notes%20(v2).md>)"))
    }

    @MainActor func testToolGroupsAndTurnEndMatchAfterReopening() throws {
        let calls: [JSONObject] = [
            ["id": "read", "type": "commandExecution", "command": "cat App.swift",
             "commandActions": [["type": "read", "name": "App.swift"]]],
            ["id": "reason", "type": "reasoning", "summary": ["thinking"]],
            ["id": "search", "type": "commandExecution", "command": "rg foo",
             "commandActions": [["type": "search", "query": "foo"]]],
            ["id": "reply", "type": "agentMessage", "text": "Done"],
            ["id": "image", "type": "imageView", "path": "/tmp/demo.png"],
        ]
        let turn: JSONObject = ["id": "t", "items": calls, "status": "completed", "durationMs": 63_000]
        let restored = ThreadViewState()
        restored.applyHistory(["turns": [turn]])
        let expectedRead = ChatMessage(id: "read", role: .tool, text: "", title: "Read App.swift", toolKind: .read, rawCommand: "cat App.swift")
        let expectedSearch = ChatMessage(id: "search", role: .tool, text: "", title: "Searched for foo", toolKind: .search, rawCommand: "rg foo")
        let expectedImage = ChatMessage(id: "image", role: .tool, text: "/tmp/demo.png", title: "View image", toolKind: .image,
                                        assets: [.init(address: "/tmp/demo.png", mime: "image/unknown")])
        let expectedRows: [TranscriptRow] = [
            .activity([expectedRead, expectedSearch]),
            .message(ChatMessage(id: "reply", role: .assistant, text: "Done", title: "Azel")),
            .activity([expectedImage]),
            .message(ChatMessage(id: "t-separator", role: .separator, text: "Took 1m 03s", title: "")),
        ]
        XCTAssertEqual(TranscriptRow.group(restored.items), expectedRows)
        for harness in [Harness.codex, .claude] {
            let store = DesktopStore()
            let session = try XCTUnwrap(DesktopSession(["id": "thread"], harness: harness))
            store.selected = session
            store.threadStates[session.id] = ThreadViewState()
            func deliver(_ method: String, _ fields: JSONObject) {
                store.receive(["method": method, "params": fields.merging(["threadId": "thread"]) { $1 }], from: harness)
            }
            deliver("turn/started", ["turn": ["id": "t"]])
            for call in calls { deliver("item/completed", ["item": call]) }
            deliver("item/reasoning/summaryTextDelta", ["itemId": "reason", "delta": "still thinking"])
            deliver("turn/completed", ["turn": turn])
            XCTAssertEqual(TranscriptRow.group(store.messages), expectedRows)
        }
    }

    func testTurnDurationRoundsToWholeSecondsAndStopsAtHours() {
        let cases: [(Int, String)] = [
            (499, "0s"), (22_340, "22s"), (22_680, "23s"), (59_499, "59s"), (59_500, "1m 00s"),
            (63_000, "1m 03s"), (3_599_499, "59m 59s"), (3_599_500, "1h 0m 00s"),
            (7_376_000, "2h 2m 56s"), (90_061_000, "25h 1m 01s"),
        ]
        for (milliseconds, label) in cases {
            let turn: JSONObject = ["id": "t", "status": "completed", "durationMs": milliseconds]
            XCTAssertEqual(ChatMessage.turnEnding(turn).map(\.text), ["Took " + label], "\(milliseconds)ms")
        }
    }

    @MainActor func testCompletionKeepsStreamedOutputWhenTheFinalPacketOmitsIt() throws {
        let store = DesktopStore()
        let thread = try XCTUnwrap(DesktopSession(["id": "active"], harness: .codex))
        store.selected = thread
        store.threadStates[thread.id] = ThreadViewState()
        func send(_ method: String, _ fields: JSONObject) {
            store.receive(["method": method, "params": fields.merging(["threadId": "active"]) { $1 }], from: .codex)
        }
        let item: JSONObject = ["type": "commandExecution", "id": "shell", "command": "pwd"]
        send("item/started", ["item": item])
        send("item/commandExecution/outputDelta", ["itemId": "shell", "delta": "/a directory"])
        send("item/completed", ["item": item.merging(["status": "completed"]) { $1 }])
        XCTAssertEqual(store.messages.first?.text, "/a directory")
        send("item/agentMessage/delta", ["itemId": "reply", "delta": "Partial answer"])
        send("item/completed", ["item": ["type": "agentMessage", "id": "reply"]])
        XCTAssertEqual(store.messages.last?.text, "Partial answer")
        send("item/completed", ["item": ["type": "agentMessage", "id": "reply", "text": "Authoritative final answer"]])
        XCTAssertEqual(store.messages.last?.text, "Authoritative final answer")
    }

    @MainActor func testDisplayEquationKeepsNaturalWidthInNarrowInspectorLayout() async throws {
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let source = "## Result\n\n| Cell | Value |\n| --- | --- |\n| A | B |\n\n$$x^2 + y^2 = z^2$$\n\n[File](main.swift)"
        let view = TranscriptMarkdown(text: source, cwd: "/tmp").environment(prefs)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -12_000, y: 0, width: 760, height: 310),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.alphaValue = 0; window.orderBack(nil)
        defer { window.orderOut(nil) }
        func equation(in view: NSView) -> NSImageView? {
            if let label = view as? NSImageView, label.image?.accessibilityDescription == "x^2 + y^2 = z^2" { return label }
            return view.subviews.lazy.compactMap { equation(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(250))
        window.setContentSize(CGSize(width: 370, height: 310))
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(equation(in: host))
        let natural = try XCTUnwrap(label.image?.size)
        XCTAssertGreaterThanOrEqual(label.bounds.width, natural.width)
        XCTAssertGreaterThanOrEqual(label.bounds.height, natural.height)
        XCTAssertLessThan(label.bounds.height, prefs.textSize * 2)
    }

    @MainActor func testUserAndAssistantTypesetAllMathDelimitersAlongsideMarkdown() async throws {
        let source = #"""
        ## Result
        - First **bold** entry
        - Second entry with `inline code`, a [local link](Model.swift), $x^2$, and \(\sqrt{x}\).

        | Sample | Value |
        | --- | --- |
        | **A** | 2 |

        $$
        \begin{pmatrix} a & b \\ c & d \end{pmatrix}
        $$

        \[
        \frac{\sum_{i=1}^{n} x_i}{\left\lVert\mathbf{x}\right\rVert_2}
        \]

        ```tex
        $literal$
        ```
        """#
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let items = [MessageRole.user, .assistant].map { ChatMessage(id: $0.rawValue, role: $0, text: source, title: "") }
        let root = VStack { TranscriptRows(messages: items, cwd: "/tmp") }.padding(12)
            .frame(width: 740, height: 800, alignment: .topLeading).background(PanelColor.canvas)
            .environment(prefs).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -12_000, y: 0, width: 740, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        func mathImages(_ view: NSView) -> [NSImageView] {
            if let image = view as? NSImageView, image.image?.accessibilityDescription != nil { return [image] }
            return view.subviews.flatMap { mathImages($0) }
        }
        var labels: [NSImageView] = []
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            labels = mathImages(host)
        } while labels.count < 4 && ContinuousClock.now < deadline
        let expected = [#"\begin{pmatrix} a & b \\ c & d \end{pmatrix}"#,
                        #"\frac{\sum_{i=1}^{n} x_i}{\left\lVert\mathbf{x}\right\rVert_2}"#]
        let rendered = labels.compactMap { $0.image?.accessibilityDescription }
        XCTAssertEqual(rendered.sorted(), (expected + expected).sorted())
        for label in labels {
            XCTAssertGreaterThan(try XCTUnwrap(label.image).size.height, 0)
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "transcript-math-markdown"
        add(attachment)
        if let out = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            let directory = URL(fileURLWithPath: out, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("transcript-math-markdown.png"))
        }
    }
}

extension TranscriptTests {
    func testOutlyingHistoryDurationsDoNotOverflowOrWrap() {
        let turn: JSONObject = ["id": "t", "status": "completed", "durationMs": Int.max]
        let rounded = Int.max / 1000 + 1
        XCTAssertTrue(ChatMessage.turnEnding(turn).first?.text.hasPrefix("Took \(rounded / 3600)h ") == true)

        let invalid: JSONObject = ["id": "t", "status": "completed", "startedAt": Int.min, "completedAt": Int.max]
        XCTAssertEqual(ChatMessage.turnEnding(invalid, savedDuration: 6_500).first?.text, "Took 7s")
        XCTAssertEqual(ChatMessage.turnEnding(invalid).first?.text, "")
        let seconds: JSONObject = ["id": "t", "status": "completed", "startedAt": -5, "completedAt": 60]
        XCTAssertEqual(ChatMessage.turnEnding(seconds).first?.text, "Took 1m 05s")
    }

    func testOnlyActiveGoalsWithARunningTurnAccumulateTimeFromTheLatestUpdate() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        func goal(_ status: String, _ used: Int) throws -> ComposerGoal {
            try XCTUnwrap(ComposerGoal(["objective": "Check the chart", "status": status, "timeUsedSeconds": used,
                                        "updatedAt": 9_940.0]))
        }
        let earlier = now.addingTimeInterval(-180)
        let recent = now.addingTimeInterval(-15)
        XCTAssertEqual(try goal("paused", 90).elapsed(at: now, runningSince: earlier), "1m 30s")
        XCTAssertEqual(try goal("active", 90).elapsed(at: now, runningSince: nil), "1m 30s")
        XCTAssertEqual(try goal("active", 90).elapsed(at: now, runningSince: earlier), "2m 30s")
        XCTAssertEqual(try goal("active", 90).elapsed(at: now, runningSince: recent), "1m 45s")
        XCTAssertEqual(try goal("active", -1).elapsed(at: now, runningSince: recent), "15s")
        XCTAssertEqual(try goal("active", .max).elapsed(at: now, runningSince: recent),
                       "\(Int.max / 3600)h \(Int.max / 60 % 60)m")
    }
}

extension TranscriptTests {
    @MainActor
    func testImageViewsUseTheSameGalleryLiveAndAfterReopeningOnEveryHarness() throws {
        let path = "/tmp/plot #1.png"
        let read: JSONObject = [
            "id": "view", "type": "commandExecution", "status": "completed",
            "command": "Read(plot #1.png)", "cwd": "/tmp",
            "commandActions": [["type": "read", "name": "plot #1.png", "path": path]]
        ]
        for harness in Harness.allCases {
            let item: JSONObject = harness == .codex ? ["id": "view", "type": "imageView", "path": path] : read
            let store = DesktopStore()
            let session = try XCTUnwrap(DesktopSession(["id": "thread"], harness: harness))
            store.selected = session
            store.threadStates[session.id] = ThreadViewState()
            store.receive(["method": "item/completed", "params": ["threadId": "thread", "item": item] as JSONObject], from: harness)
            let restored = ThreadViewState()
            restored.applyHistory(["turns": [["id": "turn", "status": "completed", "items": [item]] as JSONObject]])
            for message in [store.messages.first, restored.items.first] {
                let view = try XCTUnwrap(message)
                XCTAssertEqual(view.toolKind, .image)
                XCTAssertTrue(view.hasImageOutput)
                XCTAssertEqual(view.assets.first?.destination(cwd: "/")?.path, path)
            }
        }
        for fields: JSONObject in [["status": "declined"], ["status": "failed"], ["command": "head plot.png"]] {
            let item = read.merging(fields) { $1 }
            XCTAssertEqual(ChatMessage.fromItem(item)?.toolKind, .read)
        }
    }
}
