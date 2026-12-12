import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class PastePerformanceTests: XCTestCase {
    func testLargeTIFFPaste() async throws { try await paste(.tiff, as: .tiff) }
    func testLargePNGPaste() async throws { try await paste(.png, as: .png) }

    private func paste(_ format: NSBitmapImageRep.FileType, as type: NSPasteboard.PasteboardType) async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2560, pixelsHigh: 1600,
                                                   bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        arc4random_buf(try XCTUnwrap(image.bitmapData), image.bytesPerRow * image.pixelsHigh)
        let bytes = try XCTUnwrap(image.representation(using: format, properties: [:]))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        XCTAssertTrue(board.setData(bytes, forType: type))

        let editor = MessageEditor.Editor()
        let store = DesktopStore()
        editor.pasteAttachments = { store.attachments.append(contentsOf: $0) }
        let start = ContinuousClock.now
        XCTAssertTrue(editor.readSelection(from: board, type: type))
        let returned = ContinuousClock.now
        var last = returned
        var longest = last - start
        while store.attachments.first?.imageAsset == nil, ContinuousClock.now - start < .seconds(8) {
            try await Task.sleep(for: .milliseconds(1), tolerance: .zero)
            let now = ContinuousClock.now
            longest = max(longest, now - last)
            last = now
        }
        let asset = try XCTUnwrap(store.attachments.first?.imageAsset)
        XCTAssertEqual(asset.mime, "image/png")
        XCTAssertEqual(store.attachments.count, 1)
        print("PERF paste \(bytes.count) bytes, returned \(returned - start), longest gap \(longest), ready \(last - start)")
    }
}
