import Foundation
import XCTest
@testable import AzelMac

@MainActor
final class WorkspaceHistoryTests: XCTestCase {
    func testNewChatKeepsAnAttachmentOnlyDraftAndForwardChanges() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = DesktopPreferences(directory: folder)
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        navigation.newChat(nil, store: store, prefs: prefs)
        let audio = try XCTUnwrap(ComposerAttachment(url: folder.appendingPathComponent("sample.wav")))
        let video = try XCTUnwrap(ComposerAttachment(url: folder.appendingPathComponent("movie.mp4")))
        store.attachments = [audio]
        navigation.newChat(nil, store: store, prefs: prefs)
        XCTAssertTrue(store.attachments.isEmpty)
        store.attachments = [video]
        navigation.navigateHistory(-1, store: store)
        XCTAssertEqual(store.attachments.map(\.id), [audio.id])
        store.attachments.append(video)
        navigation.navigateHistory(1, store: store)
        XCTAssertEqual(store.attachments.map(\.id), [video.id])
        navigation.navigateHistory(-1, store: store)
        XCTAssertEqual(store.attachments.map(\.id), [audio.id, video.id])
        store.attachments.removeAll()
        navigation.navigateHistory(1, store: store)
        navigation.navigateHistory(-1, store: store)
        XCTAssertTrue(store.attachments.isEmpty)
    }

    func testDeliveryInProgressCannotMoveHistoryOrChangeTheOpenDirectory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let prefs = DesktopPreferences(directory: folder)
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        let first = try XCTUnwrap(DesktopSession(["id": "first", "cwd": "/first"], harness: .codex))
        let second = try XCTUnwrap(DesktopSession(["id": "second", "cwd": "/second"], harness: .codex))
        for session in [first, second] {
            let state = ThreadViewState()
            state.resumed = true
            store.threadStates[session.id] = state
        }
        navigation.visit(first, store: store)
        let previous = navigation.historyIndex
        navigation.perform(.openFolder, store: store, prefs: prefs)
        let selection = try XCTUnwrap(navigation.filePicker)
        store.submitting = true
        XCTAssertNil(navigation.historyDestination(-1, store: store))
        XCTAssertFalse(store.canArchive(first.id))
        selection.choose([folder])
        XCTAssertEqual(store.cwd, "/first")
        navigation.visit(second, store: store)
        XCTAssertEqual(navigation.historyIndex, previous)
        navigation.navigateHistory(-1, store: store)
        XCTAssertEqual(navigation.historyIndex, previous)
        navigation.newChat(nil, store: store, prefs: prefs)
        XCTAssertEqual(navigation.historyIndex, previous)
        XCTAssertEqual(store.cwd, "/first")
        XCTAssertEqual(store.selected?.id, first.id)
        store.submitting = false
        navigation.navigateHistory(-1, store: store)
        XCTAssertNil(store.selected)
        navigation.navigateHistory(1, store: store)
        XCTAssertEqual(store.selected?.id, first.id)
    }
}
