import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

/// Opt-in timings of whole-workspace updates. Run with `AZEL_PERF=1 swift test --filter WorkspacePerformanceTests`.
@MainActor
final class WorkspacePerformanceTests: XCTestCase {
    private struct Fixture {
        let store: DesktopStore
        let window: NSWindow
        let host: NSView
    }

    private func fixture(turns: Int = 40, chats: Int = 150) throws -> Fixture {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let prefs = DesktopPreferences(directory: directory)
        let store = DesktopStore()
        store.started = true
        // Without a runtime the model catalog would load forever, animating the composer's skeleton.
        store.catalogFailures = Set(Harness.allCases)
        for index in 0..<chats {
            let session = try XCTUnwrap(DesktopSession(["id": "chat-\(index)", "name": "Chat number \(index) about a topic",
                                                        "cwd": "/tmp", "updatedAt": 1_780_000_000 - index * 600],
                                                       harness: index.isMultiple(of: 3) ? .claude : .codex))
            store.sessionIndex[session.id] = session
        }
        store.rebuildSessions()
        let selected = store.sessions[0]
        store.selected = selected
        let state = ThreadViewState()
        state.items = Self.transcript(turns: turns)
        store.threadStates[selected.id] = state
        store.updateDisplay()
        let root = WorkspaceView().environment(store).environment(prefs).environment(DesktopNavigation())
        let frame = CGRect(x: -12_000, y: 0, width: 1180, height: 775)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        addTeardownBlock { window.orderOut(nil) }
        return Fixture(store: store, window: window, host: host)
    }

    static func transcript(turns: Int) -> [ChatMessage] {
        var items: [ChatMessage] = []
        for turn in 0..<turns {
            items.append(ChatMessage(id: "u\(turn)", role: .user, text: "Please look at item \(turn) and fix the **bug** in `module\(turn).swift`.", title: "You"))
            for call in 0..<6 {
                var tool = ChatMessage(id: "t\(turn)-\(call)", role: .tool, text: (0..<8).map { "output line \($0)" }.joined(separator: "\n"),
                                       title: "rg -n pattern\(call) Sources", toolKind: .command)
                tool.toolStatus = "completed"
                items.append(tool)
            }
            let reply = """
            ## Findings for item \(turn)

            The issue comes from a *stale* cache in `Store.swift`. I changed three things:

            1. The loader now **invalidates** entries when the file changes.
            2. The view reads the cached value once per update.
            3. Tests cover the [edge case](https://example.com/\(turn)).

            ```swift
            func load(_ id: Int) -> Value {
                cache[id] ?? compute(id)
            }
            ```

            Everything else stays the same, and the change is covered by `testLoaderInvalidates`.
            """
            items.append(ChatMessage(id: "a\(turn)", role: .assistant, text: reply, title: "Azel"))
            items.append(ChatMessage(id: "s\(turn)", role: .separator, text: "Took 42s", title: ""))
        }
        return items
    }

    private func flush(_ fixture: Fixture) {
        RunLoop.current.run(until: Date())
        fixture.host.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
    }

    private func settle(_ fixture: Fixture) async throws {
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(50))
            flush(fixture)
        }
    }

    private func measure(_ label: String, iterations: Int, _ fixture: Fixture, _ step: (Int) -> Void) -> Double {
        let start = ContinuousClock.now
        for index in 0..<iterations {
            step(index)
            flush(fixture)
        }
        let elapsed = ContinuousClock.now - start
        let milliseconds = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        print("PERF \(label): \(String(format: "%.2f", milliseconds / Double(iterations))) ms per update")
        return milliseconds
    }

    func testTypingInTheComposer() async throws {
        let fixture = try fixture()
        try await settle(fixture)
        _ = measure("typing", iterations: 120, fixture) { index in
            fixture.store.draft += index.isMultiple(of: 6) ? " " : "a"
        }
    }

    func testStreamingIntoTheLatestReply() async throws {
        let fixture = try fixture()
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        state.turnID = "live"
        state.items.append(ChatMessage(id: "u-live", role: .user, text: "Explain the change.", title: "You"))
        state.items.append(ChatMessage(id: "a-live", role: .assistant, text: "Here is", title: "Azel"))
        store.updateDisplay()
        try await settle(fixture)
        _ = measure("streaming", iterations: Int(ProcessInfo.processInfo.environment["AZEL_PERF_ITERATIONS"] ?? "120") ?? 120, fixture) { index in
            state.items[state.items.count - 1].text += index.isMultiple(of: 25) ? "\n\nNext paragraph" : " word\(index)"
            store.updateDisplay()
        }
    }

    func testSidebarHoverStateDoesNotTouchTranscript() async throws {
        let fixture = try fixture()
        try await settle(fixture)
        _ = measure("notice", iterations: 60, fixture) { index in
            fixture.store.notice = index.isMultiple(of: 2) ? "Something happened" : nil
        }
    }
}

extension WorkspacePerformanceTests {
    /// Set `AZEL_PERF_HISTORY` to a saved `thread/read` result to time opening that history.
    func testOpeningASavedHistory() async throws {
        guard let path = ProcessInfo.processInfo.environment["AZEL_PERF_HISTORY"] else { throw XCTSkip("No saved history") }
        let fixture = try fixture(turns: 1)
        try await settle(fixture)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        var clock = ContinuousClock.now
        func lap(_ label: String) {
            let elapsed = ContinuousClock.now - clock
            print("PERF history \(label): \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms")
            clock = ContinuousClock.now
        }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSONObject)
        lap("decode")
        let raw = try XCTUnwrap(reply["thread"] as? JSONObject)
        let store = fixture.store
        let state = try XCTUnwrap(store.selected.flatMap { store.threadStates[$0.id] })
        state.applyHistory(raw)
        lap("apply")
        store.updateDisplay()
        lap("display")
        flush(fixture)
        lap("first layout")
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(30)); flush(fixture) }
        clock = ContinuousClock.now
        for _ in 0..<5 { flush(fixture) }
        lap("idle flushes")
        print("PERF history messages: \(store.messages.count)")
    }
}
