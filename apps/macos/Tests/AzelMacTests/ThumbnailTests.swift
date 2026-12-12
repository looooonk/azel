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
