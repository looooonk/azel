import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class AttachmentPerformanceTests: XCTestCase {
    /// Exercise a large lossless image through a local runtime with no model or network delay.
    func testSendingLargeImage() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let script = #"""
        import base64, json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            result = {}
            if message["method"] == "turn/start":
                request = message["params"]
                url = request["input"][1]["url"]
                assert url.startswith("data:image/png;base64,")
                assert len(base64.b64decode(url.split(",")[1])) == int(sys.argv[1])
                result = {"turn": {"id": "next"}}
            print(json.dumps({"id": message["id"], "result": result}), flush=True)
        """#
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2048, pixelsHigh: 1280,
                                                   bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        arc4random_buf(try XCTUnwrap(image.bitmapData), image.bytesPerRow * image.pixelsHigh)
        let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script, String(bytes.count)])
        }
        defer { store.shutdown() }
        let chat = try XCTUnwrap(DesktopSession(["id": "test"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        store.selected = chat
        store.threadStates[chat.id] = state
        store.draft = "Look at this"
        store.attachments = [try XCTUnwrap(ComposerAttachment(bytes))]
        _ = try await store.connect(.codex)
        let start = ContinuousClock.now
        store.send()
        let shown = ContinuousClock.now
        var last = shown
        var longest = Duration.zero
        while store.sending, ContinuousClock.now - start < .seconds(10) {
            try await Task.sleep(for: .milliseconds(1))
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        XCTAssertNil(store.notice)
        XCTAssertEqual(state.turnID, "next")
        XCTAssertEqual(store.messages.first?.assets.first?.bytes, bytes)
        print("PERF image \(bytes.count) bytes shown in \(shown - start), largest subsequent main actor gap \(longest), total \(last - start)")
    }
}
