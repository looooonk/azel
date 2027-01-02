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
    func testImageExpansionIsIndependentOfActivityAndAllowsManualOpening() async throws {
        let root = try directory()
        let prefs = DesktopPreferences(directory: root)
        XCTAssertTrue(prefs.expandedImages)
        prefs.expandedTools = true
        prefs.expandedImages = false
        XCTAssertFalse(DesktopPreferences(directory: root).expandedImages)

        let path = root.appendingPathComponent("preview.png")
        try png(.green, width: 180, height: 120).write(to: path)
        let call = try XCTUnwrap(ChatMessage.fromItem(["type": "imageView", "id": "first", "path": path.path]))
        var height: CGFloat = 0
        let view = ToolGroup(calls: [call], cwd: root.path)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .environment(prefs).environment(\.desktopMotion, nil)
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        let title = try await renderedCenter("Viewed an image", in: window)
        XCTAssertLessThan(height, 60)
        try click(title, in: window)
        _ = try await greenThumbnailCenter(in: window)
    }

    func testViewedImageOpensTheDisplayedVersionWhenAToolReusesAPath() async throws {
        let root = try directory()
        let path = root.appendingPathComponent("preview.png")
        try png(.green, width: 180, height: 120).write(to: path)
        let first = try XCTUnwrap(ChatMessage.fromItem(["type": "imageView", "id": "first", "path": path.path]))
        let second = try XCTUnwrap(ChatMessage.fromItem(["type": "imageView", "id": "second", "path": path.path]))
        let store = DesktopStore()
        store.messages = [first]
        let view = TranscriptView().environment(store).environment(DesktopPreferences(directory: root))
            .environment(\.desktopMotion, nil).transcriptImageLightbox()
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        _ = try await greenThumbnailCenter(in: window)

        // A later tool call writes its screenshot over the same temporary file.
        try png(.blue, width: 180, height: 120).write(to: path)
        store.messages = [first, ChatMessage(id: "progress", role: .assistant, text: "Checking the change.", title: ""), second]
        try await settle(window, 0.3)
        let earlier = try await greenThumbnailCenter(in: window)
        try click(earlier, in: window)
        try await waitForColor(\.greenComponent, in: window)
        try sendKey(53, "\u{1b}", to: window)
        try await settle(window)

        // Consecutive image calls share a gallery. Each page must keep its own version.
        store.messages = [first, second]
        try await settle(window, 0.3)
        let left = try await greenThumbnailCenter(in: window)
        try click(CGPoint(x: left.x + 128, y: left.y), in: window)
        try await waitForColor(\.blueComponent, in: window)
        try sendKey(123, "\u{f702}", to: window)
        try await waitForColor(\.greenComponent, in: window)
    }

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

extension FilePreviewTests {
    func testShowingPluginIcons() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let root = try directory()
        let icon = try png(.red, width: 1_440, height: 900)
        let plugins = try (0..<24).map { i in
            let path = root.appendingPathComponent("plugin-\(i).png")
            try icon.write(to: path)
            return try XCTUnwrap(ComposerPlugin(["name": "tool", "id": "tool-\(i)", "installed": true, "enabled": true,
                                                 "interface": ["displayName": "Tool \(i)", "composerIcon": path.path]]))
        }
        let prefs = DesktopPreferences(directory: root)
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        func menu(_ items: [ComposerPlugin]) -> NSWindow {
            let view = ComposerAddMenu(plugins: items, goalsEnabled: true, showGoal: {}, close: {})
                .environment(prefs).environment(store).environment(navigation)
            return window(view, size: CGSize(width: 360, height: 330))
        }
        let warm = menu([])
        try await settle(warm)
        warm.orderOut(nil)
        let start = ContinuousClock.now
        let panel = menu(plugins)
        defer { panel.orderOut(nil) }
        var firstDraw: Duration?
        let deadline = start + .seconds(3)
        repeat {
            try await settle(panel, 0.003)
            let pixels = try bitmap(in: panel)
            if firstDraw == nil { firstDraw = ContinuousClock.now - start }
            let x = pixels.pixelsWide * 20 / 360
            var red = 0
            for y in 0..<pixels.pixelsHigh {
                if let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.redComponent > 0.75, color.greenComponent < 0.44, color.blueComponent < 0.44 { red += 1 }
            }
            if red >= 20 {
                print("PERF plugin menu first draw \(firstDraw!), icons visible \(ContinuousClock.now - start)")
                try await settle(panel)
                return
            }
        } while ContinuousClock.now < deadline
        _ = try visibleText(in: panel, snapshot: "plugin-icons")
        XCTFail("Plugin icons did not appear")
    }
}

extension FilePreviewTests {
    func testPluginIconsKeepSmallBitmapsAndRefreshReplacedFiles() async throws {
        let root = try directory()
        let icons = PluginIcons()
        let image = root.appendingPathComponent("plugin.png")
        try png(.red, width: 1_024, height: 768).write(to: image)
        let loaded = await icons.thumbnail(image.path)
        let first = try XCTUnwrap(loaded)
        XCTAssertEqual(first.width, 42)
        let repeatLoad = await icons.thumbnail(image.path)
        XCTAssertTrue(first === repeatLoad)

        try png(.blue, width: 50, height: 400).write(to: image, options: .atomic)
        let changed = await icons.thumbnail(image.path)
        XCTAssertEqual(changed?.height, 42)
        XCTAssertLessThan(try XCTUnwrap(changed?.width), first.width)
        try FileManager.default.removeItem(at: image)
        let missing = await icons.thumbnail(image.path)
        XCTAssertNil(missing)

        let pdf = root.appendingPathComponent("plugin.pdf")
        let page = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        try page.dataWithPDF(inside: page.bounds).write(to: pdf)
        let vector = await icons.thumbnail(pdf.path)
        XCTAssertEqual(vector?.width, 42)
        XCTAssertEqual(vector?.height, 28)
    }
}

extension FilePreviewTests {
    func testImageMenuUsesTheFocusedPageAndDismissesBeforeTheLightbox() async throws {
        let folder = try directory()
        let path = folder.appendingPathComponent("preview.png")
        let green = try png(.green, width: 220, height: 120)
        try green.write(to: path)
        let images = [
            TranscriptAsset.path(path.path, mime: "image/png"),
            TranscriptAsset(address: "embedded", mime: "image/png", bytes: try png(.blue, width: 240, height: 140))
        ]
        let view = AssetCards(assets: images, cwd: folder.path)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transcriptImageLightbox()
        let window = window(view, acceptsKeys: true, backingScale: 2)
        defer { window.orderOut(nil) }
        try click(await greenThumbnailCenter(in: window), in: window)
        try await waitForColor(\.greenComponent, in: window)
        let center = CGPoint(x: 365, y: 215)
        try rightClickTestWindow(window, at: center)
        _ = try await renderedCenter("Show in Finder", in: window, snapshot: "local-image-menu")
        _ = try await renderedCenter("Save image", in: window)
        try sendKey(53, "\u{1b}", to: window)
        // A single settle can end on the last visible frame of the popup's fade.
        try await settle(window, 0.4)
        XCTAssertTrue(try visibleText(in: window, matching: "Show in Finder").isEmpty)
        try sendKey(124, "\u{f703}", to: window)
        try await waitForColor(\.blueComponent, in: window)
        try rightClickTestWindow(window, at: center)
        _ = try await renderedCenter("Copy image", in: window, snapshot: "embedded-image-menu")
        XCTAssertTrue(try visibleText(in: window, matching: "Show in Finder").isEmpty)
    }

    func testImageCopyKeepsOriginalBytesWhenFileChanges() throws {
        let file = try directory().appendingPathComponent("shot.png")
        let data = try png(.green, width: 960, height: 540)
        let original = ImageOriginal(data: data, url: file)
        try png(.blue, width: 30, height: 30).write(to: file)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(original.copy(to: board))
        XCTAssertEqual(board.data(forType: .png), data)
        XCTAssertEqual(original.filename, "shot.png")
        XCTAssertEqual(ImageOriginal(data: data, url: nil).filename, "Image.png")
        XCTAssertNotNil(NSImage(pasteboard: board))
    }
}
