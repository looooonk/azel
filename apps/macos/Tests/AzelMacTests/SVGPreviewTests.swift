import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    private var blueDiagram: Data {
        Data(#"""
        <svg xmlns="http://www.w3.org/2000/svg" width="40000" height="20000" viewBox="0 0 40 20">
          <rect x="4" width="32" height="20" fill="blue" />
        </svg>
        """#.utf8)
    }

    func testPastedAndAttachedSVGUseBoundedPNGImages() async throws {
        let folder = try directory()
        let url = folder.appendingPathComponent("Diagram.svg")
        try blueDiagram.write(to: url)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setData(blueDiagram, forType: .init(UTType.svg.identifier)))
        let pasted = ComposerAttachment.read(board)
        XCTAssertEqual(pasted.count, 1)
        let attached = try XCTUnwrap(ComposerAttachment.importing(url))
        for input in pasted + [attached] {
            let attachment = try await input.prepared()
            guard case let .image(data, mime, preview) = attachment.content else { return XCTFail("Expected a converted diagram") }
            XCTAssertEqual(mime, "image/png")
            XCTAssertEqual(preview.width, 320)
            XCTAssertEqual(preview.height, 160)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertLessThanOrEqual(bitmap.pixelsWide, 4096)
            XCTAssertEqual(bitmap.pixelsWide, bitmap.pixelsHigh * 2)
            XCTAssertEqual(bitmap.colorAt(x: 0, y: 0)?.alphaComponent, 0)
            let center = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            XCTAssertGreaterThan(try XCTUnwrap(center).blueComponent, 0.9)
            XCTAssertTrue((try attachment.input()["url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        }
    }

    func testLocalAndEmbeddedVectorPreviews() async throws {
        let folder = try directory()
        let url = folder.appendingPathComponent("Diagram.svg")
        try blueDiagram.write(to: url)
        let data = Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 50 25"><path fill="blue" d="M0 0H50V25H0Z"/></svg>"#.utf8)
        let inline = TranscriptAsset(address: "embedded", mime: "image/svg+xml", bytes: data)
        for file in [true, false] {
            let content = Group {
                if file { FilePreview(file: PreviewFile(url: url), cwd: folder.path) }
                else { AssetImage(asset: inline, cwd: folder.path, pixels: 1024) }
            }.environment(DesktopPreferences(directory: folder))
            let panel = window(content)
            defer { panel.orderOut(nil) }
            try await settle(panel, 0.4)
            let image = try bitmap(in: panel)
            let center = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            XCTAssertGreaterThan(try XCTUnwrap(center).blueComponent, 0.9)
            _ = try visibleText(in: panel, snapshot: file ? "svg-file" : "svg-inline")
        }
    }
}
