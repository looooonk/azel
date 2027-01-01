import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    private func messageRun(count: Int, messages: Int) -> AgentRecord {
        let start = Date(timeIntervalSince1970: 1_778_800_000)
        let slots = (1...count).map { i in
            var slot = AgentSlot(id: "a\(i)", harness: .claude, model: "claude-opus-5-6", effort: "xhigh",
                                 name: ["Parser", "Reviewer", "Tests", "Docs"][(i - 1) % 4])
            slot.begin("Check the parser for edge cases.")
            slot.taskHistory?[0] = AgentTask(text: slot.task, startedAt: start.addingTimeInterval(Double(i)))
            return slot
        }
        var record = AgentRecord(parent: "codex/root", slots: slots, finished: true)
        for i in 0..<messages {
            let from = i % (count + 1)
            let to = (from + 2) % (count + 1)
            record.mail.append(AgentMail(sequence: i + 1, from: from == 0 ? "parent" : "a\(from)",
                                         to: to == 0 ? "parent" : "a\(to)", kind: "message",
                                         text: "Case \(i + 1) passed.\n\nCheck the remaining edge cases.",
                                         sentAt: start.addingTimeInterval(Double(i + 1) * 21)))
        }
        return record
    }

    func testAgentMessageOrderAndFilters() throws {
        var record = messageRun(count: 2, messages: 3)
        record.slots.append(AgentSlot(id: "a3", harness: .codex, model: "model", effort: "medium"))
        record.mail.append(AgentMail(sequence: 4, from: "a2", to: "parent", kind: "completed", text: "Verified"))
        let history = AgentHistory(directory: nil)
        history.save(record) { XCTFail($0) }
        history.save(AgentRecord(parent: "codex/other", slots: record.slots)) { XCTFail($0) }
        let runs = AgentMessageRun.runs(in: history, parent: record.parent)
        XCTAssertEqual(runs.map(\.id), [record.id])
        let run = try XCTUnwrap(runs.first)
        let log = AgentMessageLog(run)
        XCTAssertEqual(log.lanes.map(\.label), ["Main", "a1", "a2"])
        XCTAssertEqual(log.rows.map(\.kind), ["Task", "Task", nil, nil, nil, nil])
        XCTAssertEqual(AgentMessageLog(run, filter: .main).rows.compactMap(\.sequence), [1, 2, 4])
        let peers = AgentMessageLog(run, filter: .peers)
        XCTAssertEqual(peers.rows.map(\.sequence), [3])
        XCTAssertEqual(peers.rows.first?.from, 2)
        XCTAssertEqual(peers.rows.first?.to, 1)
        XCTAssertNil(log.rows.last?.date)
        let next = AgentRecord(parent: record.parent, slots: record.slots)
        history.save(next) { XCTFail($0) }
        let second = AgentMessageRun.runs(in: history, parent: record.parent).first { $0.id == next.id }
        XCTAssertTrue(AgentMessageLog(try XCTUnwrap(second)).rows.compactMap(\.sequence).isEmpty)
    }

    func testAgentMessageDiagramTracksTheViewportAndOpensFullText() async throws {
        let store = DesktopStore(agentDirectory: nil)
        store.started = true
        defer { store.shutdown() }
        var record = messageRun(count: 16, messages: 200)
        record.slots[7].finish(.completed)
        record.slots[7].name = "Archive"
        store.selected = DesktopSession(["id": "root", "cwd": "/tmp"], harness: .codex)
        store.agentHistory.save(record) { XCTFail($0) }
        store.updateDisplay()
        let nav = InspectorNavigation()
        nav.open(.agents)
        let view = ConversationInspector(navigation: nav).popupHost()
            .environment(store).environment(DesktopPreferences(directory: try directory())).environment(DesktopNavigation())
        let window = window(view, size: CGSize(width: 365, height: 630), backingScale: 2)
        defer { window.orderOut(nil) }
        try click(await renderedCenter("Messages", in: window), in: window)
        try await settle(window, 0.35)
        let host = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? AgentMessageScroll }.first)
        let clip = scroll.contentView
        let plot = scroll.plot
        XCTAssertEqual(plot.log?.rows.count, 216)
        XCTAssertGreaterThan(clip.documentRect.width, clip.bounds.width)
        _ = try visibleText(in: window, snapshot: "messages-start")
        let ninth = AgentGraphLayout.header + 8.5 * AgentGraphLayout.rowHeight
        try click(plot.convert(CGPoint(x: plot.bounds.width - 14, y: ninth), to: nil), in: window)
        try await settle(window)
        XCTAssertGreaterThan(clip.bounds.minX, 0)
        clip.scroll(to: CGPoint(x: 220, y: 120 * AgentGraphLayout.rowHeight))
        scroll.reflectScrolledClipView(clip)
        try await settle(window)
        XCTAssertEqual(plot.frame, clip.bounds)
        XCTAssertEqual(plot.metrics.visibleRows(in: plot.frame, count: 216).first, 120)
        let controls = try XCTUnwrap(plot.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(controls.contains { $0.accessibilityLabel() == "Open transcript for Archive" })
        let labels = try visibleText(in: window, snapshot: "messages-scrolled").map(\.0)
        XCTAssertFalse(labels.contains { $0.contains("Case") || $0.contains("passed") || $0 == "Message" }, "\(labels)")
        try click(plot.convert(CGPoint(x: 165, y: AgentGraphLayout.header + AgentGraphLayout.rowHeight / 2), to: nil), in: window)
        try await settle(window)
        XCTAssertEqual(plot.selected, 120)
        _ = try center("remaining edge cases", in: window, snapshot: "message-detail")
        XCTAssertEqual(clip.bounds.minX, 220, accuracy: 1)
        let header = CGPoint(x: plot.metrics.x(8) - clip.bounds.minX, y: 19)
        try click(plot.convert(header, to: nil), in: window)
        _ = try await renderedCenter("Archive", in: window, snapshot: "messages-transcript")
        _ = try center("No transcript", in: window)
        try click(CGPoint(x: 20, y: host.bounds.height - 67), in: window)
        _ = try await renderedCenter("remaining edge cases", in: window)
        XCTAssertEqual(clip.bounds.origin, CGPoint(x: 220, y: 120 * AgentGraphLayout.rowHeight))
        XCTAssertEqual(plot.selected, 120)
        try click(CGPoint(x: host.bounds.width - 50, y: host.bounds.height - 60), in: window)
        try click(await renderedCenter("Between subagents", in: window, snapshot: "messages-menu"), in: window)
        try await settle(window, 0.3)
        let filtered = try XCTUnwrap(descendants(of: host).compactMap { $0 as? AgentMessageScroll }.first?.plot.log)
        XCTAssertEqual(filtered.revision.filter, .peers)
        XCTAssertFalse(filtered.rows.isEmpty)
        XCTAssertTrue(filtered.rows.allSatisfy { $0.from > 0 && $0.to > 0 })
    }

    func testAgentMessageLiveUpdatesRespectScrollPosition() async throws {
        let store = DesktopStore(agentDirectory: nil)
        store.started = true
        defer { store.shutdown() }
        store.selected = DesktopSession(["id": "root", "cwd": "/tmp"], harness: .codex)
        var record = messageRun(count: 4, messages: 42)
        record.finished = false
        func publish() {
            store.agentHistory.save(record) { XCTFail($0) }
            store.updateDisplay()
        }
        publish()
        let nav = InspectorNavigation()
        nav.open(.agents)
        nav.pages.showsAgentMessages = true
        let view = ConversationInspector(navigation: nav)
            .environment(store).environment(DesktopPreferences(directory: try directory())).environment(DesktopNavigation())
        let window = window(view, size: CGSize(width: 490, height: 530), backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let host = try XCTUnwrap(window.contentView)
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? AgentMessageScroll }.first)
        let clip = scroll.contentView
        XCTAssertEqual(clip.bounds.maxY, clip.documentRect.height, accuracy: 1)
        record.mail.append(AgentMail(sequence: 43, from: "a2", to: "a1", kind: "message", text: "New result", sentAt: Date()))
        publish()
        try await settle(window)
        XCTAssertEqual(scroll.plot.log?.rows.count, 47)
        XCTAssertEqual(clip.bounds.maxY, clip.documentRect.height, accuracy: 1)
        _ = try visibleText(in: window, snapshot: "messages-live")
        clip.scroll(to: CGPoint(x: 0, y: 144))
        scroll.reflectScrolledClipView(clip)
        record.slots[1].finish(.completed, result: "Done")
        record.mail.append(AgentMail(sequence: 44, from: "a2", to: "parent", kind: "completed",
                                     text: "Done", sentAt: Date().addingTimeInterval(-0.01)))
        record.slots[1].begin("One more check")
        publish()
        try await settle(window)
        XCTAssertEqual(scroll.plot.log?.rows.last?.kind, "Follow-up")
        XCTAssertEqual(clip.bounds.minY, 144, accuracy: 1)
        try click(CGPoint(x: host.bounds.width - 22, y: host.bounds.height - 60), in: window)
        try await settle(window)
        XCTAssertEqual(clip.bounds.maxY, clip.documentRect.height, accuracy: 1)
    }
}
