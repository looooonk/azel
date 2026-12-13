import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class OutputRateTests: XCTestCase {
    func testCompletedSpeedRoundsHalfUpAndKeepsTheEstimateMark() {
        XCTAssertEqual(OutputSpeed(value: 118.49, estimated: false).label, "118 tok/s")
        XCTAssertEqual(OutputSpeed(value: 118.5, estimated: false).label, "119 tok/s")
        XCTAssertEqual(OutputSpeed(value: 118.9, estimated: true).label, "≈119 tok/s")
    }

    func testTurnFooterShowsOnlyStatusAndSpeed() {
        XCTAssertEqual(TranscriptPresentation.turnFooter("Took 44s · 50 tok/s"), "50 tok/s")
        XCTAssertEqual(TranscriptPresentation.turnFooter("Took 1h 3m 27s"), "")
        XCTAssertEqual(TranscriptPresentation.turnFooter("Interrupted · Took 1m 05s · ≈53 tok/s"), "Interrupted · ≈53 tok/s")
        XCTAssertEqual(TranscriptPresentation.turnFooter("Failed · Took 2s"), "Failed")
    }

    func testLiveDurationShowsAtMostTwoUnits() {
        for (seconds, label) in [(0, "0s"), (59, "59s"), (60, "1m 0s"), (207, "3m 27s"),
                                 (3599, "59m 59s"), (3600, "1h 0m"), (9299, "2h 34m")] {
            XCTAssertEqual(TranscriptPresentation.compactDuration(seconds: seconds), label)
        }
    }

    func testBufferedPacketsInterleavedReasoningAndSilentPluginGap() throws {
        var stream = StreamOutputRate()
        stream.record(900, at: 0)
        stream.record(900, at: 0)
        XCTAssertNil(stream.rate)
        stream.record(2, at: 0.125)
        stream.record(3, at: 0.125)
        XCTAssertEqual(stream.rate, 40)
        stream.record(500, at: 10)
        stream.record(500, at: 10)
        XCTAssertEqual(stream.rate, 40)
        stream.record(10, at: 10.25)
        stream.resume()
        stream.record(900, at: 30)
        stream.record(10, at: 30.25)
        XCTAssertEqual(stream.average, 40)
        XCTAssertEqual(stream.rate, 40)
    }

    @MainActor func testTurnRateHandlesToolWaitsUsageOrderAndHistoryOnEveryHarness() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = TurnSpeedHistory(directory: folder)
        for harness in Harness.allCases {
            let store = DesktopStore(turnSpeedHistory: cache)
            let session = try XCTUnwrap(DesktopSession(["id": "thread"], harness: harness))
            let state = ThreadViewState()
            store.selected = session
            store.threadStates[session.id] = state
            func send(_ method: String, _ params: JSONObject, at time: Double, turn: String = "t") {
                let ids: JSONObject = ["threadId": "thread", "turnId": turn]
                store.receive(["method": method, "params": ids.merging(params) { _, value in value }], from: harness, at: time)
            }
            func activity(_ type: String, at time: Double, fields: JSONObject = [:]) {
                send("turn/modelActivity", ["activity": fields.merging(["type": type]) { $1 }], at: time)
            }
            func usage(last: Int, total: Int, at time: Double) {
                send("thread/tokenUsage/updated", ["tokenUsage": ["total": ["outputTokens": total], "last": ["outputTokens": last]]], at: time)
            }
            send("turn/started", ["turn": ["id": "t"]], at: 0)
            activity("generating", at: 2)
            send("item/reasoning/textDelta", ["itemId": "r", "delta": "Opening packet."], at: 3)
            activity("toolInput", at: 4, fields: ["estimatedTokens": 40])
            XCTAssertEqual(store.liveOutputRate, 40)
            if harness == .claude { activity("usage", at: 5, fields: ["outputTokens": 100]) }
            activity("waitingForTool", at: 5)
            send("item/commandExecution/outputDelta", ["itemId": "tool", "delta": String(repeating: "x", count: 6000)], at: 18)
            send("item/agentMessage/delta", ["itemId": "old", "delta": "old event"], at: 20, turn: "old")
            activity("generating", at: 40)
            if harness == .codex { usage(last: 100, total: 100, at: 41) }
            send("item/agentMessage/delta", ["itemId": "a", "delta": "Buffered first reply"], at: 42)
            XCTAssertEqual(store.liveOutputRate, 40)
            activity("toolInput", at: 43, fields: ["estimatedTokens": 40])
            if harness == .claude { activity("usage", at: 44, fields: ["outputTokens": 250]) }
            else {
                if harness == .codex { usage(last: 250, total: 350, at: 44) }
                activity("usage", at: 44, fields: ["outputTokens": 350])
            }
            let turn: JSONObject = ["id": "t", "status": "completed", "durationMs": 44000]
            send("turn/completed", ["turn": turn], at: 44)
            XCTAssertNil(store.liveOutputRate)
            XCTAssertNil(store.liveTurnStarted)
            XCTAssertEqual(store.messages.last?.text, "Took 44s · 50 tok/s")
            let items: [JSONObject] = [["type": "agentMessage", "id": "a", "text": "Buffered first reply"]]
            let replay = turn.merging(["items": items]) { $1 }
            let saved = cache.records(for: session.id)
            XCTAssertEqual(ThreadHistory(["turns": [replay]], speeds: saved).items.last?.text, store.messages.last?.text)
            let revised = turn.merging(["items": []]) { $1 }
            XCTAssertEqual(ThreadHistory(["turns": [revised]], speeds: saved).items.last?.text, "Took 44s")
        }
    }

    func testPartialObservationAndMissingUsage() {
        for witnessed in [true, false] {
            let rate = TurnOutputRate(id: "t", harness: .antigravity, witnessedStart: witnessed)
            for time in [0.0, 0.5] {
                rate.record("turn/modelActivity", ["activity": ["type": "toolInput", "estimatedTokens": 25] as JSONObject], at: time)
            }
            XCTAssertEqual(rate.live, 50)
            XCTAssertEqual(rate.summary(at: 20)?.label, witnessed ? "≈50 tok/s" : nil)
        }
    }

    func testMismatchedCodexReceiptDoesNotProduceAProviderAverage() {
        let rate = TurnOutputRate(id: "turn", harness: .codex, witnessedStart: true)
        rate.record("turn/modelActivity", ["activity": ["type": "generating"]], at: 1)
        rate.codexReport(50, at: 2)
        rate.record("turn/modelActivity", ["activity": ["type": "usage", "outputTokens": 95] as JSONObject], at: 9)
        XCTAssertNil(rate.summary(at: 10))
    }

    @MainActor func testTranscriptShowsLiveAndCompletedSpeed() throws {
        let store = DesktopStore()
        store.messages = [ChatMessage(id: "answer", role: .assistant, text: "The command finished.", title: "Azel"),
                          ChatMessage(id: "end", role: .separator, text: "Took 44s · 50 tok/s", title: "")]
        store.activeLabel = "Waiting for tool results"
        store.liveTurnStarted = Date.now.addingTimeInterval(-207)
        store.liveOutputRate = 40
        store.busy = true
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let host = NSHostingView(rootView: TranscriptView().environment(store).environment(prefs).frame(width: 560, height: 230))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 230)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "transcript-output-rate"
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("transcript-output-rate.png"))
        }
    }
}

extension OutputRateTests {
    @MainActor func testReusedPositionOnlyShowsSpeedForTheMatchingReply() throws {
        let session = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .antigravity))
        let reply = ChatMessage(id: "r", role: .assistant, text: "First answer", title: "Azel")
        let record = TurnSpeedRecord(id: "t", speed: OutputSpeed(value: 50, estimated: false), durationMs: 12_000,
                                     status: "completed", fingerprint: TurnSpeedRecord.fingerprint([reply][...]))
        for text in [reply.text, "Rewritten answer"] {
            let store = DesktopStore()
            let state = ThreadViewState()
            state.speeds[record.id] = record
            state.turnID = record.id
            state.items = [ChatMessage(id: "r", role: .assistant, text: text, title: "Azel")]
            store.threadStates[session.id] = state
            store.selected = session
            let params: JSONObject = ["threadId": session.threadID, "turn": ["id": record.id, "status": "completed"]]
            store.receive(["method": "turn/completed", "params": params], from: .antigravity)
            XCTAssertEqual(store.messages.last?.text, text == reply.text ? "Took 12s · 50 tok/s" : "")
            store.newChat()
            XCTAssertTrue(state.speeds.isEmpty)
        }
    }

    func testTurnSpeedWritesStayOrderedForAnImmediateReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = TurnSpeedHistory(directory: folder)
        for number in 1...25 {
            let speed = OutputSpeed(value: Double(number), estimated: false)
            let record = TurnSpeedRecord(id: "t", speed: speed, durationMs: nil, status: "completed", fingerprint: Data())
            cache.save(record, for: "thread")
        }
        XCTAssertEqual(cache.records(for: "thread")["t"]?.speed.value, 25)
    }
}
