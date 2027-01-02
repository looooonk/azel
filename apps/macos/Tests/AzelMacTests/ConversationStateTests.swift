import XCTest
@testable import AzelMac

final class ConversationStateTests: XCTestCase {
    private func prompt(_ id: String, _ text: String = "same", clientID: String? = nil, image: UInt8? = nil) -> ChatMessage {
        ChatMessage(id: id, role: .user, text: text, title: "You",
                    assets: image.map { [TranscriptAsset(address: id, bytes: Data([$0]))] } ?? [], clientID: clientID)
    }

    func testEchoesWithoutClientIDsSettleIdenticalPromptsInOrder() {
        let items = [prompt("first"), prompt("second"), prompt("pictured", image: 1)]
        var echoes = PromptEchoes()
        for item in items { echoes.expect(item.id) }
        let received = [prompt("a"), prompt("a"), prompt("b"), prompt("c"), prompt("d", image: 2), prompt("e", image: 1)]
        XCTAssertEqual(received.map { echoes.displayID(for: $0, among: items) },
                       ["first", "first", "second", "c", "d", "pictured"])
    }

    func testReplayedPromptDoesNotSettleAPendingOne() {
        let items = [prompt("earlier"), prompt("steer")]
        var echoes = PromptEchoes()
        echoes.expect("steer")
        XCTAssertEqual(echoes.displayID(for: items[0], among: items), "earlier")
        XCTAssertEqual(echoes.displayID(for: prompt("other", clientID: "elsewhere"), among: items), "other")
        XCTAssertEqual(echoes.displayID(for: prompt("echo", clientID: "steer"), among: items), "steer")
        XCTAssertFalse(echoes.stopExpecting("steer"))
    }

    func testOnlyAReleasedIdleChatUnloadsItsTranscript() {
        func remaining(_ prepare: (ThreadViewState) -> Void) -> Int {
            let state = ThreadViewState()
            state.items = [prompt("sent")]
            prepare(state)
            state.unloadIfReleased()
            return state.items.count
        }
        XCTAssertEqual(remaining { $0.resumed = true }, 1)
        XCTAssertEqual(remaining { $0.turnID = "turn" }, 1)
        XCTAssertEqual(remaining { $0.release = Task {} }, 1)
        XCTAssertEqual(remaining { _ in }, 0)
    }
}
