import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ComposerLiveTests: XCTestCase {
    func testPlanAndRegularTurnsOnCodex() async throws { try await conversation(.codex) }
    func testPlanAndRegularTurnsOnClaudeCode() async throws { try await conversation(.claude) }

    func testImagePastesOnCodex() async throws { try await imageConversation(.codex) }
    func testImagePastesOnClaudeCode() async throws { try await imageConversation(.claude) }

    func testSteerAndQueueOnCodex() async throws { try await steerAndQueue(.codex) }
    func testSteerAndQueueOnAntigravity() async throws { try await steerAndQueue(.antigravity) }
    func testSteerAndQueueOnClaudeCode() async throws { try await steerAndQueue(.claude) }

    func testReopeningAChatReadsItsHistoryOnCodex() async throws { try await reopen(.codex) }
    func testReopeningAChatReadsItsHistoryOnClaudeCode() async throws { try await reopen(.claude) }

    func testATurnFinishingInTheBackgroundMarksItsChatUnreadOnCodex() async throws { try await backgroundTurn(.codex) }
    func testATurnFinishingInTheBackgroundMarksItsChatUnreadOnClaudeCode() async throws { try await backgroundTurn(.claude) }

    /// A turn that finishes after its chat is left marks the chat unread until the chat is opened again.
    private func backgroundTurn(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-unread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : ($0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.permission = "Full Access"
        func until(_ label: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(150))
            while !condition() {
                if let notice = store.notice { throw DesktopError("\(label): \(notice)") }
                guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Timed out: \(label)") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        // The command keeps the turn running after the chat is left.
        store.draft = "Run the shell command `sleep 8` in the current folder. After it finishes, reply with just the word cobalt."
        store.send()
        try await until("turn starts") { store.selected.flatMap { store.threadStates[$0.id]?.turnID } != nil && !store.sending }
        let session = try XCTUnwrap(store.selected)
        try await until("command running") {
            store.messages.contains { $0.role == .tool && $0.progress == .running } || !store.busy
        }
        XCTAssertTrue(store.messages.contains { $0.role == .tool && $0.progress == .running })
        store.newChat()
        XCTAssertTrue(store.unread.isEmpty)
        try await until("background turn finishes") { store.threadStates[session.id]?.turnID == nil }
        XCTAssertEqual(store.unread, [session.id])

        store.open(session)
        XCTAssertTrue(store.unread.isEmpty, "Opening the chat reads its finished turn.")
        try await until("history reads") { !store.loading }
        XCTAssertTrue(store.messages.contains { $0.role == .assistant && $0.text.localizedCaseInsensitiveContains("cobalt") })
        XCTAssertTrue(store.messages.contains { $0.role == .tool && $0.progress == .finished })
        XCTAssertFalse(store.messages.contains { $0.progress == .running })
        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        print("Live unread passed \(harness.title), \(model.name).")
    }

    /// Leaving a chat releases its history, and opening it again reads the history back from the runtime.
    private func reopen(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        // A pending title keeps the subscription alive. This test needs a
        // released conversation so reopening must read the saved history.
        store.chatDefaults.automaticTitles = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-reopen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { harness == .codex ? $0.id == "gpt-6-luna" : ($0.name.contains("Haiku") && $0.name.contains("5.5")) })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.draft = "Reply with just the word quartz. No tools."
        store.send()
        try await settle(store)
        let session = try XCTUnwrap(store.selected)
        func conversation() -> [String] {
            store.messages.filter { [.user, .assistant].contains($0.role) }.map { "\($0.role): \($0.text)" }
        }
        let shown = conversation()
        XCTAssertEqual(shown.count, 2, "\(shown)")

        store.newChat()
        XCTAssertTrue(store.messages.isEmpty)
        let released = try XCTUnwrap(store.threadStates[session.id])
        XCTAssertFalse(released.resumed)
        store.open(session)
        XCTAssertTrue(store.loading)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while store.loading {
            guard ContinuousClock.now < deadline else { throw DesktopError("The history was not read.") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if let notice = store.notice { throw DesktopError(notice) }
        XCTAssertEqual(conversation(), shown)
        XCTAssertEqual(store.messages.last?.role, .separator, "The finished turn ends with its duration.")

        if harness == .codex {
            // Exercise the large-history fallback on a small real conversation without
            // generating a 64 MiB transcript or starting another model turn.
            let snapshot = try await peer.readThread(["threadId": session.threadID], pages: true)
            let history = try await snapshot.history(peer: peer)
            XCTAssertEqual(history.items.filter { [.user, .assistant].contains($0.role) }.map { "\($0.role): \($0.text)" }, shown)
            let state = try XCTUnwrap(store.threadStates[session.id])
            state.usesHistoryPages = true
            state.apply(history)
            _ = try await store.prepareThread(session, peer: peer, choices: store.composerChoices, directory: folder.path,
                                              project: nil, title: session.title)
            XCTAssertTrue(state.resumed)
            XCTAssertEqual(state.items, history.items)
        }

        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        print("Live reopen passed \(harness.title), \(model.name): \(shown)")
    }

    private func steerAndQueue(_ harness: Harness) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_LIVE_COMPOSER"] == "1" else { throw XCTSkip("Opt-in live model test") }
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("azel-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        store.cwd = folder.path
        store.harness = harness
        let peer = try await store.connect(harness)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { model in
            switch harness {
            case .codex: model.id == "gpt-6-luna"
            case .claude: model.name.contains("Haiku") && model.name.contains("5.5")
            case .antigravity: model.id == "gemini-4-hydrogen"
            }
        })
        store.chooseModel(model.id)
        store.effort = "medium"
        store.permission = "Full Access"
        func until(_ label: String, seconds: Int = 150, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !condition() {
                if let notice = store.notice { throw DesktopError("\(label): \(notice)") }
                guard ContinuousClock.now < deadline else { store.stop(); throw DesktopError("Timed out: \(label)") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        store.draft = "Run the shell command `sleep 15` in the current folder. After it finishes, reply with just the word cobalt."
        store.send()
        try await until("first turn starts") { store.selected.flatMap { store.threadStates[$0.id]?.turnID } != nil && !store.sending }
        let session = try XCTUnwrap(store.selected)

        // Tab queues two follow-ups. One is edited and the other cancelled before the turn ends.
        for text in ["Reply with just the word basalt.", "Reply with just the word granite."] {
            store.draft = text
            store.deliver(.afterTurn)
            try await until("queue \(text)") { !store.submitting }
        }
        XCTAssertEqual(store.queue.map(\.text), ["Reply with just the word basalt.", "Reply with just the word granite."])
        store.editQueued(store.queue[0], text: "Reply with just the word quartz.")
        try await until("edit") { store.queue.first?.text == "Reply with just the word quartz." }
        store.cancelQueued(store.queue[1])
        try await until("cancel") { store.queue.count == 1 }

        // Return sends a message into the running turn.
        store.draft = "Also end that reply with the word amber."
        store.deliver(.now)
        let steerID = try XCTUnwrap(store.messages.last?.id)
        XCTAssertEqual(store.messages.last?.text, "Also end that reply with the word amber.")
        XCTAssertTrue(store.draft.isEmpty)
        try await until("steer") { !store.submitting }
        XCTAssertTrue(store.draft.isEmpty)

        // The queued message starts on its own once the turn ends.
        try await until("queued turn finishes", seconds: 240) {
            !store.busy && store.queue.isEmpty
                && store.messages.contains { $0.role == .assistant && $0.text.localizedCaseInsensitiveContains("quartz") }
        }
        let users = store.messages.filter { $0.role == .user }.map(\.text)
        XCTAssertEqual(store.messages.first { $0.text == "Also end that reply with the word amber." }?.id, steerID)
        let steered = try XCTUnwrap(store.turns.first { $0.messages.contains { $0.id == steerID } })
        let fold = try XCTUnwrap(steered.fold)
        XCTAssertEqual(steered.messages.first?.role, .user)
        XCTAssertTrue(steered.messages[fold.work..<fold.reply].contains { $0.id == steerID })
        XCTAssertEqual(users.count, 3, "\(users)")
        XCTAssertEqual(users.last, "Reply with just the word quartz.")
        XCTAssertTrue(users.contains("Also end that reply with the word amber."), "\(users)")
        XCTAssertFalse(users.contains { $0.contains("granite") || $0.contains("basalt") }, "\(users)")
        if harness == .antigravity {
            _ = try await peer.request("thread/release", ["threadId": session.threadID])
            _ = try await peer.request("thread/archive", ["threadId": session.threadID])
            return
        }
        let read = try await peer.request("thread/read", ["threadId": session.threadID, "includeTurns": true])
        let turns = try XCTUnwrap((read["thread"] as? JSONObject)?["turns"] as? [JSONObject])
        XCTAssertEqual(turns.count, 2, "The steer joined the first turn and the queued message started the second.")

        // Codex keeps a stopped turn's queue for the user to send. Claude Code sends it once the turn stops.
        store.draft = "Run the shell command `sleep 15`, then reply with just the word slate."
        store.send()
        try await until("third turn starts") { store.threadStates[session.id]?.turnID != nil && !store.sending }
        store.draft = "Reply with just the word jasper."
        store.deliver(.afterTurn)
        try await until("queue after stop") { !store.submitting && store.queue.count == 1 }
        store.stop()
        try await until("stopped turn ends") { !store.busy || store.queue.isEmpty }
        let leftBehind = store.queue.first
        XCTAssertEqual(leftBehind != nil, harness == .codex)
        if let leftBehind { store.startQueued(leftBehind) }
        try await until("left-behind message runs", seconds: 240) {
            !store.busy && store.queue.isEmpty
                && store.messages.contains { $0.role == .assistant && $0.text.localizedCaseInsensitiveContains("jasper") }
        }
        if harness == .claude { _ = try await peer.request("thread/release", ["threadId": session.threadID]) }
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
        print("Live steer and queue passed \(harness.title), \(model.name): \(users), sent after stop: \(leftBehind?.text ?? "automatically")")
    }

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
            store.attachments.append(contentsOf: ComposerAttachment.read(board))
            XCTAssertEqual(store.attachments.count, colors.count)
        }
        try paste([.red, .blue])
        store.send()
        try await settle(store)
        let first = try XCTUnwrap(store.messages.last { $0.role == .assistant }).text.lowercased()
        XCTAssertNotNil(first.range(of: "(?s)red.*blue", options: [.regularExpression, .caseInsensitive]), first)
        XCTAssertTrue(store.attachments.isEmpty)
        try paste([.green])
        store.send()
        try await settle(store)
        let second = try XCTUnwrap(store.messages.last { $0.role == .assistant }).text.lowercased()
        XCTAssertTrue(second.contains("green"), second)
        XCTAssertTrue(store.attachments.isEmpty)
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
        let planRequest = try XCTUnwrap(store.messages.last { $0.role == .user }, "The request shows as soon as it is sent.")
        XCTAssertTrue(planRequest.text.hasPrefix("Give me a short plan"), planRequest.text)
        // An in-flight turn keeps its captured settings, while the next turn uses the new mode.
        store.planMode = false
        try await settle(store)
        XCTAssertEqual(store.messages.filter { $0.role == .user }.map(\.id), [planRequest.id])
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
        let request = try XCTUnwrap(store.messages.last)
        XCTAssertEqual(request.role, .user)
        XCTAssertTrue(request.text.hasPrefix("Reply with just the word quartz."), request.text)
        try await settle(store)
        // The runtime's copy of each request takes the place of the one shown on sending.
        XCTAssertEqual(store.messages.filter { $0.role == .user }.map(\.id), [planRequest.id, request.id])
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

    /// The opt-in fixtures contain a spoken "copper lantern" and a blue-then-yellow clip.
    func testAstraMediaAndPersistentEffort() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_LIVE_COMPOSER"] == "1", let path = env["AZEL_LIVE_MEDIA_DIR"] else {
            throw XCTSkip("Set AZEL_LIVE_COMPOSER and AZEL_LIVE_MEDIA_DIR to run media turns.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let store = DesktopStore()
        defer { store.shutdown() }
        store.started = true
        store.harness = .codex
        store.cwd = folder.path
        let peer = try await store.connect(.codex)
        try await store.fetchModels(peer, version: store.refreshVersion)
        let model = try XCTUnwrap(store.models.first { $0.id == "gpt-6.3-astra" })
        XCTAssertTrue(model.efforts.contains("persistent"))
        store.chooseModel(model.id)
        store.effort = "low"

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects([folder.appendingPathComponent("recording.wav") as NSURL]))
        store.attachments = ComposerAttachment.read(board)
        XCTAssertEqual(store.attachments.map(\.title), ["recording.wav"])
        store.draft = "Transcribe the spoken secret phrase. Reply with just the phrase. No tools."
        store.send()
        try await settle(store)
        let audio = try XCTUnwrap(store.messages.last { $0.role == .assistant })
        XCTAssertTrue(audio.text.localizedCaseInsensitiveContains("copper lantern"), audio.text)

        store.addComposerFiles([folder.appendingPathComponent("clip.mp4")])
        store.draft = "Use Video Understanding to inspect the clip. Name the two colors in order."
        store.send()
        try await settle(store)
        let video = try XCTUnwrap(store.messages.last { $0.role == .assistant })
        XCTAssertNotNil(video.text.range(of: "blue.*yellow", options: [.regularExpression, .caseInsensitive]), video.text)
        XCTAssertTrue(store.attachments.isEmpty)

        store.effort = "persistent"
        store.draft = "Reply with exactly PERSISTENT-42 and finish this turn. No tools."
        store.send()
        try await settle(store)
        XCTAssertEqual(store.messages.last { $0.role == .assistant }?.text.trimmingCharacters(in: .whitespacesAndNewlines), "PERSISTENT-42")
        let session = try XCTUnwrap(store.selected)
        _ = try await peer.request("thread/archive", ["threadId": session.threadID])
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
