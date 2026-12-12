import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class OutgoingMessageTests: XCTestCase {
    /// A runtime that takes half a second to resume a chat, then starts the turn or, with `fail`, refuses it.
    private static let runtime = #"""
    import json, sys, time
    def send(obj):
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
    for line in sys.stdin:
        message = json.loads(line)
        method, params = message.get("method"), message.get("params", {})
        if "id" not in message:
            continue
        if method == "thread/resume":
            time.sleep(0.5)
            earlier = {"type": "userMessage", "id": "earlier", "content": [{"type": "text", "text": "Earlier"}]}
            send({"id": message["id"], "result": {"thread": {"id": params["threadId"], "turns": [
                {"id": "first", "status": "completed", "durationMs": 1000, "items": [earlier]}]}}})
        elif method == "turn/start" and sys.argv[1] == "fail":
            send({"id": message["id"], "error": {"code": -32000, "message": "The runtime could not start."}})
        elif method == "turn/start":
            thread = params["threadId"]
            item = {"type": "userMessage", "id": "server-request", "clientId": params["clientUserMessageId"],
                    "content": params["input"]}
            send({"method": "turn/started", "params": {"threadId": thread, "turn": {"id": "second"}}})
            send({"method": "item/started", "params": {"threadId": thread, "item": item}})
            send({"id": message["id"], "result": {"turn": {"id": "second"}}})
            send({"method": "item/completed", "params": {"threadId": thread, "item": item}})
            send({"method": "turn/completed", "params": {"threadId": thread, "turn": {
                "id": "second", "status": "completed", "durationMs": 2000, "items": [item]}}})
        else:
            send({"id": message["id"], "result": {}})
    """#

    private func store(_ mode: String) -> DesktopStore {
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.runtime, mode])
        }
        addTeardownBlock { @MainActor in store.shutdown() }
        let chat = DesktopSession(["id": "chat"], harness: .codex)
        store.selected = chat
        store.threadStates[chat?.id ?? ""] = ThreadViewState()
        store.draft = "Hello there"
        return store
    }

    private func until(_ store: DesktopStore, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testSentRequestShowsAtOnceAndTheRuntimesCopyTakesItsPlace() async throws {
        let store = store("start")
        store.send()
        let shown = try XCTUnwrap(store.messages.last)
        XCTAssertEqual(shown.role, .user)
        XCTAssertEqual(shown.text, "Hello there")
        XCTAssertEqual(store.draft, "")
        let chat = store.selected
        store.selected = DesktopSession(["id": "other"], harness: .codex)
        store.updateDisplay()
        XCTAssertFalse(store.messages.contains { $0.id == shown.id }, "The request shows only in the chat it was sent from.")
        store.selected = chat
        store.updateDisplay()

        try await until(store) { !store.busy && !store.sending }
        XCTAssertNil(store.notice)
        let requests = store.messages.filter { $0.role == .user }
        XCTAssertEqual(requests.map(\.text), ["Earlier", "Hello there"])
        XCTAssertEqual(requests.last?.id, shown.id, "The row keeps its identity when the runtime reports it.")
        XCTAssertEqual(store.messages.last?.text, "Took 2s")
    }

    func testDelayedEchoesReconcileByClientIDAndLeaveOtherMessagesAlone() throws {
        let state = ThreadViewState()
        for id in ["first", "second"] {
            state.hold(try XCTUnwrap(ChatMessage.outgoing(id: id, input: DesktopStore.turnInput("same", attachments: []))))
        }
        let other = ChatMessage(id: "external", role: .user, text: "from another client", title: "You")
        state.put(other)
        state.put(ChatMessage(id: "b", role: .user, text: "same", title: "You", clientID: "second"))
        for _ in 0..<2 {
            state.put(ChatMessage(id: "a", role: .user, text: "same", title: "You"))
        }
        XCTAssertEqual(state.items.map(\.id), ["first", "second", "external"])
        XCTAssertEqual(state.items.last, other)
    }

    func testOptimisticImageEchoKeepsBothThumbnailIdentitiesAndAttachmentOrder() async throws {
        let store = store("start")
        let attachments = try [NSColor.red, NSColor.blue].map { color in
            let image = NSImage(size: CGSize(width: 16, height: 16), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            return try XCTUnwrap(ComposerAttachment(try XCTUnwrap(image.tiffRepresentation)))
        }
        store.attachments = attachments
        store.send()
        let shown = try XCTUnwrap(store.messages.last)
        XCTAssertEqual(shown.assets.map(\.id), attachments.map { $0.id.uuidString })
        XCTAssertTrue(store.attachments.isEmpty)
        try await until(store) { !store.sending && !store.busy }
        XCTAssertNil(store.notice)
        let echoed = try XCTUnwrap(store.messages.last { $0.role == .user })
        XCTAssertEqual(echoed.assets.map(\.id), shown.assets.map(\.id))
        XCTAssertEqual(echoed.assets.map(\.bytes), attachments.map { $0.imageAsset?.bytes })

        // Only identical images can retain their old thumbnail.
        let state = try XCTUnwrap(store.threadStates["codex/chat"])
        var replaced = echoed
        replaced.assets = Array(replaced.assets.reversed())
        state.put(replaced)
        XCTAssertEqual(state.items.last { $0.role == .user }?.assets, replaced.assets)
    }

    func testFailedEncodingLeavesOtherRuntimeRequestsAvailable() async throws {
        let store = store("start")
        let peer = try await store.connect(.codex)
        do {
            _ = try await peer.request("invalid", ["number": Double.infinity])
            XCTFail("The encoder must reject nonfinite values")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The request cannot be encoded as JSON.")
        }
        _ = try await peer.request("model/list")
    }

    func testRequestThatNeverStartsReturnsToTheComposer() async throws {
        let store = store("fail")
        store.send()
        XCTAssertEqual(store.messages.last?.text, "Hello there")
        try await until(store) { !store.sending }
        XCTAssertEqual(store.notice, "The runtime could not start.")
        XCTAssertEqual(store.messages.filter { $0.role == .user }.map(\.text), ["Earlier"])
        XCTAssertEqual(store.draft, "Hello there")
    }
}

extension OutgoingMessageTests {
    func testReturnInTheSameEventAsPasteSendsCapturedImagesInOrder() async throws {
        let store = store("start")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let items = try [NSColor.red, .blue, .red].map { color in
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(try ComposerImageImportTests.tiff(color), forType: .tiff))
            return item
        }
        XCTAssertTrue(board.writeObjects(items))
        let editor = MessageEditor.Editor()
        editor.pasteAttachments = { store.attachments.append(contentsOf: $0) }
        XCTAssertTrue(editor.readSelection(from: board))
        let pasted = store.attachments
        XCTAssertEqual(pasted.count, 3)
        store.send()
        store.draft = "Later"
        XCTAssertTrue(store.attachments.isEmpty)
        try await until(store) { !store.sending && !store.busy }
        XCTAssertNil(store.notice)
        let echoed = try XCTUnwrap(store.messages.last { $0.role == .user })
        XCTAssertEqual(echoed.assets.map(\.id), pasted.map { $0.id.uuidString })
        XCTAssertEqual(echoed.assets.map(\.bytes), pasted.map { $0.imageAsset?.bytes })
        XCTAssertNotNil(echoed.assets.first?.bytes)
        XCTAssertEqual(echoed.text, "Hello there")
        XCTAssertEqual(store.draft, "Later")
    }
}
