import Foundation
import XCTest
@testable import AzelMac

final class LargeHistoryTests: XCTestCase {
    func testPacketScanStaysInsideTheReadBuffer() throws {
        let payload = String(repeating: "π", count: 70_000)
        let reply = #"{"id":10,"result":"\#(payload)"}"# + "\n"
        let extra = #"{"id":11,"result":{}}"# + "\n"
        let bytes = Array((extra + reply + extra).utf8)
        let start = extra.utf8.count
        let newline = start + reply.utf8.count - 1
        var decoder = RuntimePackets.Decoder()
        XCTAssertTrue(decoder.read(bytes[start..<start]).isEmpty)
        XCTAssertTrue(decoder.read(bytes[start..<65_536]).isEmpty)
        XCTAssertTrue(decoder.read(bytes[65_536..<newline]).isEmpty)
        let messages = decoder.read(bytes[newline...newline]).flatMap { $0 }
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["id"] as? Int, 10)
        XCTAssertEqual(messages.first?["result"] as? String, payload)
    }

    func testOversizedPacketsFailOnlyMatchingRequestsAndKeepTheNextPacket() throws {
        let payload = String(repeating: "long text", count: 200)
        let packets = [
            #"{"id":42,"result":{"thread":{"id":9,"text":"\#(payload)"}}}"#,
            #"{"error":{"message":"\#(payload)"}, "id": 46}"#,
            #"{"method":"notify","params":{"id":42,"result":"\#(payload)"}}"#,
            #"{"id":"approve","method":"approval","params":{"id":46,"result":"\#(payload)"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"after"}}"#,
            #"{"id":44,"result":{}}"#,
        ]
        let bytes = Array((packets.joined(separator: "\n") + "\n").utf8)
        for size in [1, 15, 128, 513, bytes.count] {
            var decoder = RuntimePackets.Decoder(limit: 512)
            var messages: [JSONObject] = []
            for index in stride(from: 0, to: bytes.count, by: size) {
                let chunk = bytes[index..<min(index + size, bytes.count)]
                messages.append(contentsOf: decoder.read(chunk).flatMap { $0 })
            }
            XCTAssertEqual(messages.count, packets.count)
            guard messages.count == packets.count else { continue }
            XCTAssertEqual(messages.compactMap { $0["id"] as? Int }, [42, 46, 44])
            XCTAssertTrue(messages[0]["error"] is RuntimePacketLimit)
            XCTAssertTrue(messages[1]["error"] is RuntimePacketLimit)
            XCTAssertNil(messages[2]["id"])
            XCTAssertEqual(messages[2]["method"] as? String, RuntimePacketLimit.notification)
            XCTAssertEqual(messages[3]["id"] as? String, "approve")
            XCTAssertEqual(messages[3]["method"] as? String, RuntimePacketLimit.notification)
            XCTAssertEqual(messages[4]["method"] as? String, "item/agentMessage/delta")
        }
    }
}

extension LargeHistoryTests {
    private static let fixture = #"""
    import json, sys
    mode = sys.argv[1]
    reads, pages, resumes, releases = 0, 0, 0, 0
    def turn(index):
        return {"id":"t"+str(index),"status":"completed","items":[
            {"id":"r"+str(index),"type":"agentMessage","text":"[Page](file%d.swift)" % index}]}
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        method, params = request["method"], request["params"]
        result = {}
        if method == "thread/read":
            reads += 1
            thread = {"id":"big","cwd":"/tmp/project","model":"test"}
            if params["includeTurns"]:
                thread["turns"] = [turn(i) for i in range(30)]
            result = {"thread":thread}
        elif method == "thread/turns/list":
            pages += 1
            assert params["itemsView"] == "full" and params["sortDirection"] == "asc"
            if params["limit"] > 16:
                result = {"data":[turn(i) for i in range(30)]}
            else:
                index = int(params.get("cursor", 0))
                last = 3 if mode == "changed" and resumes else 2
                cursor = str(index + 1) if index < last else None
                result = {"data":[turn(index)], "nextCursor":"1" if mode == "loop" else cursor}
        elif method == "thread/resume":
            resumes += 1
            assert params["excludeTurns"] and params["initialTurnsPage"]["limit"] == 1
            latest = turn(3 if mode == "changed" else 2)
            if mode == "busy":
                latest["status"] = "inProgress"
            result = {"thread":{"id":"big","turns":[]}, "initialTurnsPage":{"data":[latest]}}
        elif method == "thread/unsubscribe":
            releases += 1
        elif method == "counts":
            result = {"reads":reads,"pages":pages,"resumes":resumes,"releases":releases}
        print(json.dumps({"id":request["id"],"result":result}),flush=True)
    """#

    @MainActor private func makePeer(_ mode: String) throws -> RuntimePeer {
        let peer = RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                               arguments: ["-u", "-c", Self.fixture, mode], packetLimit: 1024)
        try peer.launch()
        return peer
    }

    @MainActor func testReadInPagesAndResumeWithOneFreshnessCheck() async throws {
        for mode in ["unchanged", "changed", "busy"] {
            let peer = try makePeer(mode)
            defer { peer.shutdown() }
            let params: JSONObject = ["threadId": "big"]
            let snapshot = try await peer.readThread(params)
            XCTAssertTrue(snapshot.paged)
            let history = try await snapshot.history(peer: peer)
            XCTAssertEqual(history.items.map(\.id), ["r0", "t0-separator", "r1", "t1-separator", "r2", "t2-separator"])
            XCTAssertEqual(history.activity.sources.providers["Cited links"]?.links.count, 3)
            let state = ThreadViewState()
            state.usesHistoryPages = true
            state.apply(history)
            do {
                try await peer.resume("big", parameters: params, state: state)
                XCTAssertNotEqual(mode, "busy")
            } catch {
                XCTAssertEqual(mode, "busy")
                XCTAssertTrue(error.localizedDescription.contains("running turn"))
            }
            let counts = try await peer.request("counts")
            XCTAssertEqual(state.resumed, mode != "busy")
            XCTAssertEqual(counts["reads"] as? Int, mode == "changed" ? 3 : 2)
            XCTAssertEqual(counts["pages"] as? Int, mode == "changed" ? 9 : 4)
            XCTAssertEqual(counts["resumes"] as? Int, mode == "changed" ? 2 : 1)
            XCTAssertEqual(counts["releases"] as? Int, mode == "unchanged" ? 0 : 1)
            XCTAssertEqual(state.items.last?.id, mode == "changed" ? "t3-separator" : "t2-separator")
        }
    }

    @MainActor func testCancelledAndRepeatingPagesDoNotLoopOrPublishPartialHistory() async throws {
        let peer = try makePeer("loop")
        defer { peer.shutdown() }
        let snapshot = try await peer.readThread(["threadId": "big"], pages: true)
        do {
            _ = try await snapshot.history(peer: peer) { false }
            XCTFail("A stale selection must not continue reading pages")
        } catch is CancellationError {}
        do {
            _ = try await snapshot.history(peer: peer)
            XCTFail("A repeated cursor must stop pagination")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("repeated"))
        }
        let counts = try await peer.request("counts")
        XCTAssertEqual(counts["pages"] as? Int, 3)
    }
}

extension LargeHistoryTests {
    func testHistoryPreservesCommandDetailsAndResolvesLateAgentNames() throws {
        let json = #"""
        {"cwd":"/tmp","turns":[
            {"id":"first","status":"completed","items":[
                {"id":"command","type":"commandExecution","command":"echo check","aggregatedOutput":"check","status":"inProgress"},
                {"id":"agent","type":"collabAgentToolCall","receiverThreadIds":["child"]}
            ]},
            {"id":"next","status":"inProgress","items":[
                {"id":"read","type":"commandExecution","command":"cat note.txt","cwd":"/tmp","status":"failed",
                 "commandActions":[{"type":"read","path":"note.txt","name":"note.txt"}]},
                {"id":"name","type":"subAgentActivity","agentThreadId":"child","agentPath":"/root/reader"}
            ]}
        ]}
        """#
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject)
        let history = ThreadHistory(raw)
        let command = try XCTUnwrap(history.items.first)
        XCTAssertEqual(command, ChatMessage(id: "command", role: .tool, text: "check", title: "echo check",
                                            toolKind: .command, toolStatus: "finished", rawCommand: "echo check"))
        XCTAssertEqual(history.items[1].agents.first?.name, "reader")
        let read = try XCTUnwrap(history.items.first { $0.id == "read" })
        XCTAssertEqual(read.toolKind, .read)
        XCTAssertEqual(read.title, "Command failed (cat note.txt)")
        XCTAssertEqual(read.assets.first?.address, "file:///tmp/note.txt")
        XCTAssertEqual(history.activity.sources.providers["Workspace"]?.sortedLinks.first?.url.path, "/tmp/note.txt")
        XCTAssertEqual(history.runningTurn?.id, "next")
    }
}

extension LargeHistoryTests {
    func testCommandWithoutDirectoryUsesThreadForSourcesAndViewerForAssets() throws {
        let actions: [JSONObject] = [
            ["type": "read", "path": "Sources/one #1.swift"],
            ["type": "read", "path": "/tmp/two.swift"],
            ["type": "read", "path": "Sources/../three.swift"]
        ]
        let command: JSONObject = ["id": "files", "type": "commandExecution", "commandActions": actions]
        let history = ThreadHistory(["cwd": "/tmp/chat", "turns": [["items": [command]]]])
        let message = try XCTUnwrap(history.items.first)
        let links = try XCTUnwrap(history.activity.sources.providers["Workspace"]?.links)
        let paths = ["/tmp/chat/Sources/one #1.swift", "/tmp/two.swift", "/tmp/chat/three.swift"]
        XCTAssertEqual(Set(links.keys.map(\.path)), Set(paths))
        XCTAssertEqual(message.assets.first?.destination(cwd: "/viewer")?.path, "/viewer/Sources/one #1.swift")
        XCTAssertEqual(message.assets, ChatMessage.fromItem(command)?.assets)
        let live = RuntimeItems(method: "item/completed", params: ["item": command], activity: .init(), cwd: "/tmp/chat")
        XCTAssertEqual(live.messages.first?.assets, message.assets)
        XCTAssertEqual(live.activity.sources, history.activity.sources)
    }

    func testMixedCommandReadsKeepLiteralPathsAndShareDuplicateAssets() throws {
        let relative = "Sources/../Sources/runner #2 (50%)?.swift"
        let absolute = "/tmp/Other/結果.md"
        let actions: [JSONObject] = [
            ["type": "read", "path": relative],
            ["type": "search", "query": "results"],
            ["type": "read", "path": absolute],
            ["type": "read", "path": relative]
        ]
        let command: JSONObject = ["id": "reads", "type": "commandExecution", "commandActions": actions,
                                   "cwd": "/tmp/Example", "command": "Check sources"]
        let history = ThreadHistory(["turns": [["items": [command]]]])
        let message = try XCTUnwrap(history.items.first)
        XCTAssertEqual(message.toolKind, .command)
        XCTAssertEqual(message.title, "Check sources")
        let paths = ["/tmp/Example/Sources/runner #2 (50%)?.swift", absolute]
        XCTAssertEqual(message.assets.compactMap { $0.destination(cwd: "/elsewhere")?.path }, paths)
        let sources = try XCTUnwrap(history.activity.sources.providers["Workspace"])
        XCTAssertEqual(Set(sources.links.keys.map(\.path)), Set(paths))
        XCTAssertEqual(message.assets, TranscriptAsset.extract(from: command))
    }
}
