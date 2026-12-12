import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class ComposerImageImportTests: XCTestCase {
    func testPendingImageFollowsItsDraftWithoutResurrectingRemovedAttachments() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prefs = DesktopPreferences(directory: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("example.tiff")
        try Self.tiff(.blue).write(to: file)
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        store.addComposerFiles([file, file])
        let first = store.attachments.removeFirst()
        let kept = try XCTUnwrap(store.attachments.first)
        navigation.newChat(nil, store: store, prefs: prefs)
        _ = try await first.prepared()
        let image = try await kept.prepared()
        XCTAssertTrue(store.attachments.isEmpty)
        XCTAssertEqual(image.imageAsset?.mime, "image/png")
        navigation.navigateHistory(-1, store: store)
        XCTAssertEqual(store.attachments.map(\.id), [kept.id])
        XCTAssertEqual(store.attachments.first?.id, image.id)
    }

    func testUnreadableImageIsNeverSubmittedAsAnEmptyRequest() async throws {
        let store = DesktopStore { _ in
            XCTFail("Invalid image should fail before opening a connection")
            return RuntimePeer(harness: .codex, executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        store.addComposerFiles([url])
        let attachment = try XCTUnwrap(store.attachments.first)
        store.send()
        store.draft = "next draft"
        let deadline = ContinuousClock.now + .seconds(3)
        while store.sending && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(store.sending)
        XCTAssertFalse(store.busy)
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertEqual(store.draft, "next draft")
        XCTAssertEqual(store.attachments.first?.id, attachment.id)
        XCTAssertTrue(store.notice?.contains("image") == true)
    }

    static func tiff(_ color: NSColor) throws -> Data {
        let image = NSImage(size: CGSize(width: 16, height: 16), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        return try XCTUnwrap(image.tiffRepresentation)
    }
}
