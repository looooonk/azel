import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ComposerLiveTests: XCTestCase {
    func testPlanAndRegularTurnsOnCodex() async throws { try await conversation(.codex) }
    func testPlanAndRegularTurnsOnClaudeCode() async throws { try await conversation(.claude) }

    func testImagePastesOnCodex() async throws { try await imageConversation(.codex) }
    func testImagePastesOnClaudeCode() async throws { try await imageConversation(.claude) }

    private func imageConversation(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : ($0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.draft = "For this and subsequent messages, name each image’s solid color in order. Only color names. No tools."
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func paste(_ colors: [NSColor]) throws {
            board.clearContents()
            let items = try colors.map { color in
                let image = NSImage(size: CGSize(width: 100, height: 100), flipped: false) { rect in
                    color.setFill(); rect.fill(); return true
                }
                let item = NSPasteboardItem()
                item.setData(try XCTUnwrap(image.tiffRepresentation), forType: .tiff)
                return item
            }
            XCTAssertTrue(board.writeObjects(items))
            store.images.append(contentsOf: ComposerImage.read(board))
            XCTAssertEqual(store.images.count, colors.count)
        }
        try paste([.red, .blue])
        store.send()
        try await settle(store)
        let first = try XCTUnwrap(store.messages.last { $0.role == .assistant }).text.lowercased()
        XCTAssertNotNil(first.range(of: "(?s)red.*blue", options: [.regularExpression, .caseInsensitive]), first)
        XCTAssertTrue(store.images.isEmpty)
        try paste([.green])
        store.send()
        try await settle(store)
        let second = try XCTUnwrap(store.messages.last { $0.role == .assistant }).text.lowercased()
        XCTAssertTrue(second.contains("green"), second)
        XCTAssertTrue(store.images.isEmpty)
        let thread = try XCTUnwrap(store.selected)
        let history = try await peer.request("thread/read", ["threadId": thread.threadID, "includeTurns": true])
        let restored = ThreadViewState()
        restored.applyHistory(try XCTUnwrap(history["thread"] as? JSONObject))
        XCTAssertEqual(restored.items.filter { $0.role == .user }.map { $0.assets.count }, [2, 1])
        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": thread.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": thread.threadID])
    }

    private func conversation(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-composer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : ($0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.planMode = true
        store.draft = "Give me a short plan to print the word cobalt in a Python program. No tools or questions."
        store.send()
        // An in-flight turn keeps its captured settings, while the next turn uses the new mode.
        store.planMode = false
        try await settle(store)
        let session = try XCTUnwrap(store.selected)
        let plan = try XCTUnwrap(store.messages.last { $0.role == .assistant })
        XCTAssertTrue(plan.text.localizedCaseInsensitiveContains("cobalt"), plan.text)
        XCTAssertFalse(store.planMode)
        var attached: ComposerPlugin?
        if harness == .codex {
            let persisted = try await peer.request("thread/resume", ["threadId": session.threadID])
            XCTAssertEqual((persisted["collaborationMode"] as? JSONObject)?["mode"] as? String, "plan")
            let plugins = try await store.installedPlugins(in: folder.path)
            print("Live Codex returned \(plugins.count) enabled, installed plugins.")
            attached = plugins.first { $0.name == "google-drive" } ?? plugins.first
            if let attached { store.mentions = [attached] }
        } else {
            let persisted = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": false])
            XCTAssertEqual(persisted["permissionMode"] as? String, "plan")
        }
        store.draft = "Reply with just the word quartz. No tools."
        store.send()
        try await settle(store)
        let regular = try XCTUnwrap(store.messages.last { $0.role == .assistant })
        XCTAssertTrue(regular.text.localizedCaseInsensitiveContains("quartz"), regular.text)
        let read = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
        let turns = try XCTUnwrap((read["thread"] as? JSONObject)?["turns"] as? [JSONObject])
        XCTAssertGreaterThanOrEqual(turns.count, 2)
        if harness == .codex {
            let persisted = try await peer.request("thread/resume", ["threadId": session.threadID])
            XCTAssertEqual((persisted["collaborationMode"] as? JSONObject)?["mode"] as? String, "default")
            if let attached {
                let items = turns.last?["items"] as? [JSONObject] ?? []
                let content = items.first { $0["type"] as? String == "userMessage" }?["content"] as? [JSONObject] ?? []
                XCTAssertTrue(content.contains { $0["path"] as? String == "plugin://\(attached.id)" })
                XCTAssertTrue(store.mentions.isEmpty)
            }
            try await store.changeGoal(.set(objective: "Reply with the word amber, then mark this goal complete. No tools except goal completion.", budget: 2000))
            try await store.changeGoal(.status("paused"))
            try await store.readGoal(session, peer: peer)
            XCTAssertEqual(store.goal?.status, "paused")
            try await store.changeGoal(.clear)
            try await store.readGoal(session, peer: peer)
            XCTAssertNil(store.goal)
            if store.busy { store.stop(); try await settle(store) }
        } else {
            XCTAssertEqual(read["permissionMode"] as? String, "default")
        }
        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        print("Live composer passed \(harness.title), \(model.name), plan and regular turns.")
    }

    private func settle(_ store: DesktopStore) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(150))
        while store.busy || store.sending {
            guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Live turn did not finish.") }
            try await Task.sleep(for: .milliseconds(150))
        }
        if let message = store.notice { throw DesktopError(message) }
    }
}
