import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class QueueRefreshTests: XCTestCase {
    private static let script = #"""
    import json, sys, time
    mode, count, pending = sys.argv[1], 0, None
    def reply(id, payload): print(json.dumps({'id': id, 'result': payload}), flush=True)
    def notify(): print(json.dumps({'method':'thread/queue/changed','params':{'threadId':'chat'}}), flush=True)
    def item(i):
        content = [{'type':'text', 'text': str(i)}]
        if mode == 'pages': content.append({'type':'image', 'url':'data:image/png;base64,' + 'A'*900})
        return {'id': str(i), 'input': content}
    for line in sys.stdin:
        req = json.loads(line)
        if 'id' not in req: continue
        method, params = req['method'], req['params']
        if method == 'thread/queue/add':
            if mode == "fresh":
                notify()
                time.sleep(0.03)
                reply(req['id'], {'queuedSubmission':item('queued')})
                continue
            pending = req['id']
            notify()
            continue
        if method == 'thread/queue/list':
            count += 1
            if mode == 'burst':
                if count == 1:
                    for _ in range(24): notify()
                    time.sleep(0.04)
                result = {'data':[item('stale' if count == 1 else 'latest')]}
            elif mode == 'pages':
                start = int(params.get('cursor', 0))
                end = min(5, start + params['limit'])
                result = {'data':[item(i) for i in range(start,end)],
                          'nextCursor':str(end) if end < 5 else None}
            elif mode == 'fresh':
                result = {'data':[item('queued')]}
            elif mode == 'consumed':
                result = {'data':[]}
            elif 'cursor' not in params:
                result = {'data':[item(0),item(1)], 'nextCursor':'next'}
            else:
                result = {'data':[item(1),item(2)]}
            reply(req['id'], result)
            if pending is not None:
                time.sleep(0.05)
                reply(pending, {'queuedSubmission':item('already started')})
                pending = None
        else:
            reply(req['id'], {'reads':count})
    """#

    private func connect(_ mode: String) async throws -> (DesktopStore, RuntimePeer) {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.script, mode], packetLimit: 1_500)
        }
        let chat = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "active"
        store.threadStates[chat.id] = state
        store.selected = chat
        store.sessionIndex[chat.id] = chat
        store.updateDisplay()
        return (store, try await store.connect(.codex))
    }

    func testChangesDuringAReadProduceOneFreshSnapshot() async throws {
        let (store, peer) = try await connect("burst")
        defer { store.shutdown() }
        try await store.refreshQueue("chat", from: .codex)
        let deadline = ContinuousClock.now + .seconds(3)
        while store.queue.first?.id != "latest", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.queue.map(\.text), ["latest"])
        let stats = try await peer.request("stats")
        XCTAssertEqual(stats["reads"] as? Int, 2)
    }

    func testQueuePagesRecoverLargeAttachmentsAndCoalesceRepeatedRows() async throws {
        for mode in ["pages", "overlap"] {
            let (store, _) = try await connect(mode)
            defer { store.shutdown() }
            try await store.refreshQueue("chat", from: .codex)
            let count = mode == "pages" ? 5 : 3
            XCTAssertEqual(store.queue.map(\.id), (0..<count).map(String.init))
            if mode == "pages" { XCTAssertTrue(store.queue.allSatisfy { $0.attachments.count == 1 }) }
        }
    }

    func testListingPromptedByQueueAddIsNotRepeatedForTheAcknowledgment() async throws {
        let (store, peer) = try await connect("fresh")
        defer { store.shutdown() }
        store.draft = "queued"
        store.deliver(.afterTurn)
        let deadline = ContinuousClock.now + .seconds(3)
        while store.submitting || store.threadStates["codex/chat"]?.queueRead != nil {
            guard ContinuousClock.now < deadline else { return XCTFail("Queue did not settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.queue.map(\.id), ["queued"])
        let stats = try await peer.request("stats")
        XCTAssertEqual(stats["reads"] as? Int, 1)
    }

    func testLateAddReplyDoesNotResurrectAnAlreadyConsumedEntry() async throws {
        let (store, _) = try await connect("consumed")
        defer { store.shutdown() }
        store.draft = "already started"
        store.deliver(.afterTurn)
        let deadline = ContinuousClock.now + .seconds(3)
        while store.submitting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.submitting)
        XCTAssertNil(store.notice)
        XCTAssertTrue(store.queue.isEmpty)
    }
}
