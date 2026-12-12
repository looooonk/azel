import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
private final class ThumbnailSource: ObservableObject {
    @Published var pixels = 1400
    @Published var bytes = Data()
}

private struct ThumbnailFixture: View {
    @ObservedObject var source: ThumbnailSource

    var body: some View {
        AssetImage(asset: TranscriptAsset(address: "embedded", bytes: source.bytes), cwd: "/", pixels: source.pixels)
            .frame(width: 360, height: 210)
    }
}

extension FilePreviewTests {
    private func png(_ color: NSColor, width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func waitForColor(_ channel: KeyPath<NSColor, CGFloat>, in window: NSWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            try await settle(window, 0.03)
            let bitmap = try self.bitmap(in: window)
            let rgb = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            if rgb[keyPath: channel] > 0.85 { return }
        } while ContinuousClock.now < deadline
        XCTFail("Timed out waiting for the current thumbnail")
    }

    func testThumbnailReplacesBytesWithTheSameItemID() async throws {
        let source = ThumbnailSource()
        source.bytes = try png(.red, width: 30, height: 30)
        let window = window(ThumbnailFixture(source: source), size: CGSize(width: 360, height: 210))
        defer { window.orderOut(nil) }
        try await waitForColor(\.redComponent, in: window)
        source.bytes = try png(.blue, width: 30, height: 30)
        try await waitForColor(\.blueComponent, in: window)
    }

    func testResizingImagePreview() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let source = ThumbnailSource()
        source.bytes = try png(.blue, width: 2560, height: 1600)
        let window = window(ThumbnailFixture(source: source), size: CGSize(width: 360, height: 210))
        defer { window.orderOut(nil) }
        try await waitForColor(\.blueComponent, in: window)
        let start = ContinuousClock.now
        for _ in 0..<50 {
            source.pixels += 10
            try await settle(window, 0.012)
        }
        try await settle(window, 0.4)
        try await waitForColor(\.blueComponent, in: window)
        print("PERF 50 updates to image preview size in \(ContinuousClock.now - start)")
    }
}

extension FilePreviewTests {
    func testGalleryOpensTheChosenOccurrenceAndReversesZoomSteps() async throws {
        let images = [
            TranscriptAsset(address: "capture", mime: "image/png", bytes: try png(.red, width: 60, height: 50)),
            TranscriptAsset(address: "capture", mime: "image/png", bytes: try png(.blue, width: 40, height: 60))
        ]
        let view = AssetCards(assets: images, cwd: "/")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transcriptImageLightbox()
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        try click(CGPoint(x: 188, y: 389), in: window)
        try await waitForColor(\.blueComponent, in: window)
        for _ in 0..<5 {
            try click(CGPoint(x: 404, y: 33), in: window)
            try await settle(window, 0.08)
        }
        try click(CGPoint(x: 326, y: 33), in: window)
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "gallery-zoom").map(\.0)
        XCTAssertTrue(labels.contains { $0.contains("200") }, "\(labels)")
        try click(CGPoint(x: 34, y: 215), in: window)
        try await waitForColor(\.redComponent, in: window)
        let reset = try visibleText(in: window, snapshot: "gallery-previous").map(\.0)
        XCTAssertTrue(reset.contains { $0.contains("100") }, "\(reset)")
    }
}

extension FilePreviewTests {
    func testImagePreviewKeepsSmallerZoomCenteredAndCanReturnToFit() async throws {
        let folder = try directory()
        let image = folder.appendingPathComponent("Wide.png")
        try png(.red, width: 800, height: 600).write(to: image)
        let window = window(FilePreview(file: PreviewFile(url: image), cwd: folder.path),
                            size: CGSize(width: 500, height: 380), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await waitForColor(\.redComponent, in: window)
        func press(_ direction: CGFloat, times: Int) async throws {
            for _ in 0..<times {
                try click(CGPoint(x: direction < 0 ? 395 : 475, y: 25), in: window)
                try await settle(window, 0.12)
            }
        }

        func redRange() throws -> ClosedRange<Int> {
            let bitmap = try bitmap(in: window)
            let row = bitmap.pixelsHigh / 2
            let pixels = (0..<bitmap.pixelsWide).filter { x in
                guard let rgb = bitmap.colorAt(x: x, y: row)?.usingColorSpace(.sRGB) else { return false }
                return rgb.redComponent - rgb.greenComponent > 0.45
            }
            return try XCTUnwrap(pixels.first)...XCTUnwrap(pixels.last)
        }

        let original = try redRange()
        try await press(-1, times: 2)
        _ = try visibleText(in: window, snapshot: "file-image-small")
        let smaller = try redRange()
        XCTAssertEqual(smaller.count, original.count / 2, accuracy: 2)
        XCTAssertEqual(smaller.lowerBound + smaller.upperBound, original.lowerBound + original.upperBound, accuracy: 2)
        try await press(1, times: 2)
        _ = try visibleText(in: window, snapshot: "file-image-back")
        XCTAssertEqual(try redRange(), original)

        try await press(1, times: 4)
        let host = try XCTUnwrap(window.contentView)
        let clip = try XCTUnwrap(descendants(of: host).compactMap { ($0 as? NSScrollView)?.contentView }
            .first { $0.documentRect.width > $0.bounds.width * 3 })
        XCTAssertEqual(clip.bounds.midX, clip.documentRect.midX, accuracy: 2)
        XCTAssertEqual(clip.bounds.midY, clip.documentRect.midY, accuracy: 2)
        try await press(-1, times: 4)
        XCTAssertEqual(try redRange(), original)
    }
}
