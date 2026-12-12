import XCTest
@testable import AzelMac

@MainActor
final class ActiveTurnTests: XCTestCase {
    func testStreamingAndEditingMatchFreshTranscript() {
        let store = DesktopStore()
        let state = ThreadViewState()
        state.turnID = "first"
        var hidden: Set<String> = []

        func check(_ stage: String, line: UInt = #line) {
            store.displayTranscript(state, hiding: hidden)
            var visible: [ChatMessage] = []
            for (index, raw) in state.items.enumerated() {
                var item = raw
                if item.role == .assistant {
                    guard !hidden.contains(item.id) else { continue }
                    let streaming = state.turnID != nil && index == state.items.count - 1
                    item.text = TranscriptPresentation.assistantText(item.text, streaming: streaming)
                    guard !item.text.isEmpty || !item.assets.isEmpty else { continue }
                }
                visible.append(item)
            }
            visible += store.outgoing.map(\.message)
            let fresh = TranscriptTurn.partition(visible, splittingAtRequests: true)
            XCTAssertEqual(store.turns, fresh, stage, line: line)
        }
        state.items = WorkspacePerformanceTests.transcript(turns: 5)
        check("earlier history")
        for group in 0..<30 {
            if group.isMultiple(of: 11) {
                state.put(ChatMessage(id: "steer-\(group)", role: .user, text: "Keep going", title: "You"))
            }
            for call in 0..<3 {
                let id = "command-\(group)-\(call)"
                state.put(ChatMessage(id: id, role: .tool, text: "", title: "Checking"))
                if group.isMultiple(of: 2) { check("tool starts") }
                state.appendDelta("output", at: state.items.count - 1)
            }
            let id = "progress-\(group)"
            state.put(ChatMessage(id: id, role: .assistant, text: "", title: "Azel"))
            check("empty item")
            for fragment in ["##", " Heading\n", "::browser-", "complete{title=\"Used browser\"}",
                             "\n", String(repeating: "word ", count: group * 5), "\n- "] {
                state.appendDelta(fragment, at: state.items.count - 1)
                check("streaming progress")
            }
            state.appendDelta("more", at: state.items.count - 3)
            check("late tool output")
            if group == 13 {
                hidden.insert(id)
                check("hide question")
            }
            if group == 18 {
                state.put(ChatMessage(id: "progress-17", role: .tool, text: "Changed role", title: "Tool"))
                check("merge consecutive tools")
                hidden = []
                check("show question again")
            }
        }
        store.outgoing = [(nil, ChatMessage(id: "pending", role: .user, text: "Next", title: "You"))]
        check("pending steer")
        store.outgoing = []
        check("withdrawn steer")
        state.put(ChatMessage(id: "progress-2", role: .assistant, text: "earlier correction", title: "Azel"))
        check("earlier correction")
        state.items[2].text = "direct mutation before a separator"
        check("history correction")
        state.put(ChatMessage(id: "done", role: .separator, text: "Took 30s", title: ""))
        state.turnID = nil
        check("fold and final reply")
        state.turnID = "second"
        state.put(ChatMessage(id: "next", role: .user, text: "More", title: "You"))
        check("next turn")
        state.applyHistory([:])
        check("empty history")
    }
}
