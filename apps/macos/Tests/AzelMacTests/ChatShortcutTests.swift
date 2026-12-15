import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class ChatShortcutTests: XCTestCase {
    func testArrowBindingsRoundTripThroughTheRecorder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = DesktopPreferences(directory: folder)
        func capture(_ code: UInt16, _ key: KeyEquivalent, _ modifiers: NSEvent.ModifierFlags) throws -> Shortcut {
            let text = String(key.character)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: modifiers.union([.numericPad, .function]), timestamp: 0, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            return try XCTUnwrap(Shortcut(event: event))
        }
        let up = try capture(126, .upArrow, [.command, .shift])
        let down = try capture(125, .downArrow, [.command, .shift])
        XCTAssertEqual(up, prefs.shortcut(.previousUnreadOrActive))
        XCTAssertEqual(down, prefs.shortcut(.nextUnreadOrActive))
        XCTAssertEqual(up.label, "⇧⌘↑")
        XCTAssertEqual(down.label, "⇧⌘↓")
        XCTAssertNotNil(prefs.setShortcut(down, for: .search))
        let replacement = try capture(126, .upArrow, [.option, .control])
        XCTAssertNil(prefs.setShortcut(replacement, for: .nextUnreadOrActive))
        let saved = DesktopPreferences(directory: folder).shortcut(.nextUnreadOrActive)
        XCTAssertEqual(saved.key, .upArrow)
        XCTAssertEqual(saved.modifiers, [.option, .control])
    }

    func testCycleContinuesPastReadChatsWrapsAndIgnoresAgentActivity() throws {
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        func add(_ id: String, _ time: Int, _ harness: Harness = .codex) throws -> DesktopSession {
            let chat = try XCTUnwrap(DesktopSession(["id": id, "recencyAt": time, "updatedAt": 100 - time], harness: harness))
            store.sessionIndex[chat.id] = chat
            let state = ThreadViewState()
            state.resumed = true
            store.threadStates[chat.id] = state
            return chat
        }
        let newest = try add("newest", 40)
        _ = try add("idle", 30)
        let middle = try add("middle", 20, .claude)
        let oldest = try add("oldest", 10)
        store.rebuildSessions()
        func turn(_ chat: DesktopSession, _ method: String) {
            store.receive(["method": method, "params": ["threadId": chat.threadID, "turn": ["id": "turn"]]], from: chat.harness)
        }
        turn(newest, "turn/started")
        turn(middle, "turn/started")
        turn(middle, "turn/completed")
        turn(oldest, "turn/started")
        XCTAssertEqual(store.sessions.first?.id, oldest.id)
        store.draft = "unsent"
        func perform(_ action: DesktopAction) -> String? {
            navigation.perform(action, store: store, prefs: prefs)
            return store.selected?.id
        }
        XCTAssertEqual(perform(.nextUnreadOrActive), newest.id)
        navigation.navigateHistory(-1, store: store)
        XCTAssertEqual(store.draft, "unsent")
        navigation.navigateHistory(1, store: store)
        XCTAssertEqual(perform(.nextUnreadOrActive), middle.id)
        XCTAssertTrue(store.unread.isEmpty)
        XCTAssertEqual(perform(.nextUnreadOrActive), oldest.id)
        XCTAssertEqual(perform(.nextUnreadOrActive), newest.id)
        XCTAssertEqual(perform(.previousUnreadOrActive), oldest.id)
        XCTAssertEqual(perform(.previousUnreadOrActive), newest.id)

        let state = try XCTUnwrap(store.threadStates[oldest.id])
        state.put(ChatMessage(id: "steer", role: .user, text: "Continue", title: "You", sentAt: Date(timeIntervalSince1970: 50)))
        turn(oldest, "turn/completed")
        state.unloadHistory()
        navigation.newChat(nil, store: store, prefs: prefs)
        XCTAssertEqual(perform(.nextUnreadOrActive), oldest.id)
        store.submitting = true
        XCTAssertEqual(perform(.nextUnreadOrActive), oldest.id)
        store.submitting = false
        XCTAssertEqual(perform(.nextUnreadOrActive), newest.id)
        let index = navigation.historyIndex
        XCTAssertEqual(perform(.nextUnreadOrActive), newest.id)
        XCTAssertEqual(navigation.historyIndex, index)
    }
}
