import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class MediaAttachmentTests: XCTestCase {
    func testMixedFilePasteAndQueueEditPreserveMedia() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let urls = ["my clip 🎞.mp4", "notes.txt", "recording.wav"].map { folder.appendingPathComponent($0) }
        for url in urls { try Data([1]).write(to: url) }
        let store = DesktopStore()
        let editor = MessageEditor.Editor()
        editor.pasteFiles = store.addComposerFiles
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects(urls.map { $0 as NSURL }))
        XCTAssertTrue(editor.readSelection(from: board, type: .fileURL))
        XCTAssertEqual(store.attachments.map(\.title), [urls[0].lastPathComponent, "recording.wav"])
        XCTAssertEqual(store.draft, urls[1].path)

        let input = DesktopStore.turnInput("Describe both", attachments: try store.attachments.map { try $0.input() })
        let queued = try XCTUnwrap(QueuedMessage(["id": "queued", "input": input]))
        XCTAssertEqual(queued.text, "Describe both")
        XCTAssertEqual(ComposerAttachment.videoURL(queued.attachments[0]), urls[0])
        XCTAssertEqual(queued.attachments[1]["path"] as? String, urls[2].path)
        let marker = try XCTUnwrap(input[1]["text"] as? String)
        let elements = try XCTUnwrap(input[1]["text_elements"] as? [JSONObject])
        XCTAssertEqual((elements.first?["byteRange"] as? [String: Int])?["end"], marker.utf8.count)

        store.harness = .codex
        store.model = "gpt-6.3-astra"
        store.models = [try XCTUnwrap(ModelChoice(["id": store.model, "inputModalities": ["text", "image", "audio"]]))]
        XCTAssertTrue(store.validateMediaAttachments())
        store.harness = .claude
        XCTAssertFalse(store.validateMediaAttachments())
        XCTAssertEqual(store.attachments.count, 2)
        store.harness = .codex
        try FileManager.default.removeItem(at: urls[0])
        XCTAssertFalse(store.validateMediaAttachments())
    }

    func testPersistentEffortUsesTheCatalogAndModelHistoryName() throws {
        let model = try XCTUnwrap(ModelChoice(["id": "gpt-6.3-astra", "displayName": "GPT-6.3-Astra",
                                              "supportedReasoningEfforts": [["reasoningEffort": "persistent"]]]))
        XCTAssertEqual(model.name, "GPT-6.3 Astra")
        XCTAssertEqual(model.efforts.map(effortName), ["Persistent"])
        XCTAssertEqual(ModelChoice.historyName("GPT-6.3 Astra (Persistent)"), model.name)
    }
}
