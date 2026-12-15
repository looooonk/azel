import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class MessageQueueTests: XCTestCase {
    private static let runtime = #"""
    import json, sys
    queue, added = [], 0
    def send(message): print(json.dumps(message), flush=True)
    def changed(thread): send({'method':'thread/queue/changed','params':{'threadId':thread}})
    for line in sys.stdin:
        req = json.loads(line)
        if 'id' not in req: continue
        method, params = req.get('method'), req.get('params', {})
        thread = params.get('threadId')
        result = {}
        if method == 'turn/steer':
            text = params['input'][0]['text']
            if text == 'refuse':
                send({'id':req['id'],'error':{'code':-32000,'message':'Steer rejected'}})
                continue
            if text == 'too late':
                send({'method':'turn/completed','params':{'threadId':thread,'turn':{'id':params['expectedTurnId'],'status':'completed','items':[]}}})
                send({'id':req['id'],'error':{'code':-32600,'message':'no active turn to steer'}})
                continue
            send({'method':'item/started','params':{'threadId':thread,'item':{'id':params['clientUserMessageId'],'type':'userMessage','content':params['input']}}})
            result = {'turnId':params['expectedTurnId']}
        elif method == 'turn/start':
            if params['input'][0].get('text') == 'fail to start':
                send({'id':req['id'],'error':{'code':-32000,'message':'Start rejected'}})
                continue
            send({'method':'turn/started','params':{'threadId':thread,'turn':{'id':'next'}}})
            result = {'turn':{'id':'next'}}
        elif method == 'thread/queue/add':
            if params['input'][0].get('text') == 'denied':
                send({'id':req['id'],'error':{'code':-32000,'message':'Queue rejected'}})
                continue
            added += 1
            item = {'id':'q%d' % added,'input':params['input'],'clientUserMessageId':params['clientUserMessageId']}
            queue.append(item)
            changed(thread)
            result = {'queuedSubmission':item}
        elif method == 'thread/queue/list':
            result = {'data':queue,'nextCursor':None}
        elif method == 'thread/queue/update':
            item = next(item for item in queue if item['id'] == params['queuedSubmissionId'])
            item['input'] = params['input']
            changed(thread)
            result = {'queuedSubmission':item}
        elif method == 'thread/queue/delete':
            before = len(queue)
            queue[:] = [item for item in queue if item['id'] != params['queuedSubmissionId']]
            changed(thread)
            result = {'deleted':len(queue) < before}
        elif method == 'thread/queue/start':
            queue[:] = [item for item in queue if item['id'] != params['queuedSubmissionId']]
            changed(thread)
            send({'method':'turn/started','params':{'threadId':thread,'turn':{'id':'from-queue'}}})
            result = {'turn':{'id':'from-queue'}}
        send({'id':req['id'],'result':result})
    """#

    private func until(_ condition: @autoclosure () -> Bool, _ message: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopError("Timed out: \(message)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testDraftsDuringATurnSteerOrQueueAndQueuedMessagesCanChange() async throws {
        let store = DesktopStore { source in RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                          arguments: ["-u", "-c", Self.runtime]) }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[session.id] = state
        store.sessionIndex[session.id] = session
        store.selected = session
        store.model = "example"
        store.cwd = "/tmp"
        _ = try await store.connect(.codex)
        store.updateDisplay()
        XCTAssertTrue(store.busy)

        store.draft = "steer this"
        store.deliver(.now)
        let shownID = try XCTUnwrap(store.messages.last?.id)
        XCTAssertEqual(store.messages.last?.text, "steer this")
        XCTAssertTrue(store.draft.isEmpty)
        XCTAssertTrue(store.submitting)
        try await until(!store.submitting, "steer")
        XCTAssertEqual(store.messages.last?.id, shownID)
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.messages.map(\.text), ["steer this"])
        XCTAssertTrue(store.draft.isEmpty)
        XCTAssertEqual(state.turnID, "running")
        let steerDate = try XCTUnwrap(store.messages.last?.sentAt)
        XCTAssertEqual(state.lastPromptAt, steerDate)

        store.draft = "refuse"
        store.deliver(.now)
        store.draft = "new draft"
        try await until(!store.submitting, "rejected steer")
        XCTAssertEqual(state.lastPromptAt, steerDate)
        XCTAssertEqual(store.messages.map(\.text), ["steer this"])
        XCTAssertEqual(store.draft, "refuse\n\nnew draft")

        store.draft = "later"
        store.deliver(.afterTurn)
        try await until(!store.submitting, "queue")
        XCTAssertEqual(store.queue.map(\.text), ["later"])
        XCTAssertTrue(store.draft.isEmpty)

        store.editQueued(store.queue[0], text: "  later, edited ")
        try await until(store.queue.first?.text == "later, edited", "edit")
        store.cancelQueued(store.queue[0])
        try await until(store.queue.isEmpty, "cancel")

        // The runtime finishes the turn before it reads the steer, so the message starts the next turn.
        store.draft = "too late"
        store.deliver(.now)
        let fallbackID = store.messages.last?.id
        store.draft = "still editing"
        try await until(!store.submitting && !store.sending, "fallback")
        XCTAssertEqual(store.messages.last?.id, fallbackID)
        XCTAssertEqual(store.messages.last?.text, "too late")
        XCTAssertEqual(state.lastPromptAt, try XCTUnwrap(store.messages.last?.sentAt))
        XCTAssertNil(store.notice)
        XCTAssertEqual(state.turnID, "next")
        XCTAssertEqual(store.draft, "still editing")

        // A stopped turn leaves its queue for the user to send.
        store.draft = "left behind"
        store.deliver(.afterTurn)
        try await until(store.queue.count == 1, "queue after stop")
        store.receive(["method": "turn/completed", "params": ["threadId": "chat", "turn": ["id": "next", "status": "interrupted"]]],
                      from: .codex)
        XCTAssertFalse(store.busy)
        store.startQueued(store.queue[0])
        try await until(!store.submitting && store.queue.isEmpty, "start queued")
        XCTAssertNil(store.notice)
        XCTAssertEqual(state.turnID, "from-queue")
        XCTAssertTrue(store.busy)
    }

    func testComposerQueuesWithTabAndEditsQueuedMessagesInPlace() async throws {
        _ = NSApplication.shared
        let store = DesktopStore { source in RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                                          arguments: ["-u", "-c", Self.runtime]) }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[session.id] = state
        store.sessionIndex[session.id] = session
        store.selected = session
        store.model = "example"
        _ = try await store.connect(.codex)
        store.updateDisplay()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let size = CGSize(width: 720, height: 320)
        let host = NSHostingView(rootView: VStack { Spacer(); ComposerView().padding(16) }
            .frame(width: size.width, height: size.height).background(PanelColor.canvas).popupHost()
            .environment(store).environment(prefs).environment(DesktopNavigation()))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func press(_ code: UInt16, _ characters: String) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        func snapshot(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] else { return }
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        func editor(in view: NSView) -> MessageEditor.Editor? {
            view as? MessageEditor.Editor ?? view.subviews.lazy.compactMap(editor).first
        }
        try await settle()
        let composer = try XCTUnwrap(editor(in: host))
        window.makeFirstResponder(composer)
        store.draft = "queued with tab"
        try await settle()
        try press(48, "\t")
        try await until(store.queue.count == 1, "Tab queues the draft")
        XCTAssertTrue(store.draft.isEmpty)
        try await settle()
        try snapshot("queued-message")

        // The queued row's pencil opens an editor in place. Return saves it.
        try clickTestWindow(window, at: CGPoint(x: 646, y: 127))
        try await settle()
        let field = try XCTUnwrap(window.firstResponder as? NSTextView, "The queued message's editor takes focus.")
        XCTAssertEqual(field.string, "queued with tab")
        field.selectAll(nil)
        field.insertText("  ", replacementRange: field.selectedRange())
        try await settle()
        try press(36, "\r")
        try await settle()
        XCTAssertEqual(store.queue.first?.text, "queued with tab")
        XCTAssertTrue(window.firstResponder === field)
        field.selectAll(nil)
        field.insertText("edited in place", replacementRange: field.selectedRange())
        try await settle()
        try snapshot("queued-message-editing")
        try press(36, "\r")
        try await until(store.queue.first?.text == "edited in place", "Return saves the edit")
        try await settle()
        try clickTestWindow(window, at: CGPoint(x: 672, y: 127))
        try await until(store.queue.isEmpty, "The cross removes the queued message")

        // Return sends a draft into the running turn.
        try await settle()
        window.makeFirstResponder(composer)
        store.draft = "add this now"
        try await settle()
        try press(36, "\r")
        try await until(store.messages.map(\.text) == ["add this now"], "Return steers the turn")
        XCTAssertTrue(store.draft.isEmpty)
    }
}


extension MessageQueueTests {
    func testQueueDeliveryThatRacesCompletionSendsOnlyTheSubmittedDraft() async throws {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.runtime])
        }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "chat", "cwd": "/tmp"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[session.id] = state
        store.sessionIndex[session.id] = session
        store.selected = session
        store.model = "example"
        _ = try await store.connect(.codex)
        store.updateDisplay()

        store.draft = "queued before completion"
        store.deliver(.afterTurn)
        store.receive(["method": "turn/completed", "params": ["threadId": "chat", "turn": ["id": "running"]]],
                      from: .codex)
        store.draft = "private work in progress"
        let added = try XCTUnwrap(ComposerAttachment(url: URL(fileURLWithPath: "/tmp/new.wav")))
        store.attachments = [added]
        try await until(!store.submitting && !store.sending, "queue fallback")
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.messages.last?.text, "queued before completion")
        XCTAssertEqual(state.turnID, "next")
        XCTAssertEqual(store.draft, "private work in progress")
        XCTAssertEqual(state.draft, store.draft)
        XCTAssertEqual(store.attachments.map(\.id), [added.id])

        store.attachments = []
        store.draft = "fail to start"
        store.deliver(.afterTurn)
        store.receive(["method": "turn/completed", "params": ["threadId": "chat", "turn": ["id": "next"]]],
                      from: .codex)
        store.attachments = [added]
        store.draft = "another draft"
        try await until(!store.submitting && !store.sending, "failed queued delivery")
        XCTAssertEqual(store.draft, "fail to start\n\nanother draft")
        XCTAssertEqual(store.attachments.map(\.id), [added.id])
        XCTAssertEqual(store.notice, "Start rejected")
    }

    func testRepeatedQueueCursorKeepsPreviousQueue() async throws {
        let script = #"""
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if "id" in message:
                print(json.dumps({"id":message["id"], "result":{"data":[], "nextCursor":"repeated"}}))
        """#
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", script])
        }
        defer { store.shutdown() }
        let state = ThreadViewState()
        state.queue = [try XCTUnwrap(QueuedMessage(["id": "kept"]))]
        store.threadStates["codex/chat"] = state
        _ = try await store.connect(.codex)
        do {
            try await store.refreshQueue("chat", from: .codex)
            XCTFail("Expected the repeated cursor to stop the read.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("repeated"))
        }
        XCTAssertEqual(state.queue.map(\.id), ["kept"])
    }
}

extension MessageQueueTests {
    func testQueueWhileImageIsLoadingPreservesPayloadAndLaterDraft() async throws {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.runtime])
        }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[session.id] = state
        store.selected = session
        store.updateDisplay()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(try ComposerImageImportTests.tiff(.cyan), forType: .tiff)
        store.draft = "Inspect this"
        store.attachments = ComposerAttachment.read(board)
        store.deliver(.afterTurn)
        store.draft = "Still editing"
        try await until(!store.submitting, "queued paste")
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.draft, "Still editing")
        XCTAssertTrue(store.attachments.isEmpty)
        XCTAssertEqual(store.queue.first?.text, "Inspect this")
        let url = try XCTUnwrap(store.queue.first?.attachments.first?["url"] as? String)
        XCTAssertTrue(url.hasPrefix("data:image/png;base64,"))
    }
}

extension MessageQueueTests {
    func testQueuingClearsImmediatelyAndPreservesNewTypingOnSuccessAndFailure() async throws {
        let store = DesktopStore { source in
            RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", Self.runtime])
        }
        defer { store.shutdown() }
        let session = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
        let state = ThreadViewState()
        state.resumed = true
        state.turnID = "running"
        store.threadStates[session.id] = state
        store.selected = session
        store.updateDisplay()
        store.draft = "Repeat"
        store.deliver(.afterTurn)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft.append("Repeat")
        try await until(!store.submitting, "queued while typing")
        XCTAssertEqual(store.queue.map(\.text), ["Repeat"])
        XCTAssertEqual(store.draft, "Repeat")
        XCTAssertEqual(state.draft, "Repeat")

        store.draft = "Repeat"
        store.deliver(.afterTurn)
        store.draft = "Repeat"
        try await until(!store.submitting, "an identical later draft")
        XCTAssertEqual(store.draft, "Repeat")

        store.draft = "denied"
        store.deliver(.afterTurn)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft = "new text"
        try await until(!store.submitting, "queue error")
        XCTAssertEqual(store.notice, "Queue rejected")
        XCTAssertEqual(store.draft, "denied\n\nnew text")
        XCTAssertEqual(state.draft, store.draft)
    }
}

extension MessageQueueTests {
    func testFollowUpsDoNotStartAloneWhenFirstSendIsRejectedOrStopped() async throws {
        for stop in [true, false] {
            for delivery in [DraftDelivery.now, .afterTurn] {
                let store = DesktopStore { source in
                    RuntimePeer(harness: source, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                arguments: ["-u", "-c", Self.runtime])
                }
                defer { store.shutdown() }
                let session = try XCTUnwrap(DesktopSession(["id": "chat"], harness: .codex))
                let state = ThreadViewState()
                state.resumed = true
                store.threadStates[session.id] = state
                store.selected = session
                store.model = "example"
                store.draft = stop ? "stopped" : "fail to start"
                let original = store.draft
                store.send()
                XCTAssertTrue(store.busy)
                store.draft = "dependent request"
                store.deliver(delivery)
                store.draft = "later"
                if stop { store.stop() }
                try await until(!store.sending && !store.submitting, "first send failed")
                XCTAssertEqual(store.draft, original + "\n\ndependent request\n\nlater")
                XCTAssertEqual(state.draft, store.draft)
                XCTAssertTrue(store.messages.isEmpty)
                XCTAssertTrue(store.queue.isEmpty)
                XCTAssertNil(state.turnID)
                if !stop { XCTAssertEqual(store.notice, "Start rejected") }

                store.draft = "retry"
                store.send()
                store.draft = "next message"
                store.deliver(delivery)
                store.draft = "unrelated changes"
                try await until(!store.sending && !store.submitting, "follow-up after a retry")
                XCTAssertNil(store.notice)
                XCTAssertEqual(store.draft, "unrelated changes")
                XCTAssertEqual(state.turnID, "next")
                XCTAssertEqual(store.queue.map(\.text), delivery == .now ? [] : ["next message"])
                XCTAssertEqual(store.messages.map(\.text), delivery == .now ? ["retry", "next message"] : ["retry"])
            }
        }
    }
}
