import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testStaticHTMLRendersRelativeAssetsReloadsAndSwitchesToSource() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("site pages", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Report #1.HTML")
        try "h1 { color: rgb(20, 30, 40) }".write(to: root.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="70" height="30"><rect width="70" height="30" fill="blue"/></svg>"#
        try svg.write(to: folder.appendingPathComponent("local image.svg"), atomically: true, encoding: .utf8)
        let markup = """
        <!DOCTYPE html><html><head><title>Report</title><link rel="stylesheet" href="../style.css"></head>
        <body><h1>Rendered</h1><img src="local image.svg"><script>document.title = "Script ran"</script></body></html>
        """
        try markup.write(to: url, atomically: true, encoding: .utf8)
        let view = FilePreview(file: PreviewFile(url: url), cwd: root.path)
            .environment(DesktopPreferences(directory: root)).popupHost().environment(DesktopNavigation())
        let start = ContinuousClock.now
        let panel = window(view)
        defer { panel.orderOut(nil) }
        let host = try XCTUnwrap(panel.contentView)
        func webView() -> WKWebView? { descendants(of: host).compactMap { $0 as? WKWebView }.first }
        func waitForTitle(_ title: String) async throws {
            let deadline = ContinuousClock.now + .seconds(7)
            repeat {
                try await settle(panel, 0.05)
                if let web = webView(), !web.isLoading, web.title == title { return }
            } while ContinuousClock.now < deadline
            XCTFail("Page did not finish loading. Current title: \(webView()?.title ?? "none")")
        }
        try await waitForTitle("Report")
        let web = try XCTUnwrap(webView())
        if let folder = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            print("HTML first load in \(ContinuousClock.now - start)")
            let snapshot = try await web.takeSnapshot(configuration: nil)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(snapshot.tiffRepresentation)))
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let directory = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("html-page.png"))
        }
        let color = try await web.evaluateJavaScript("getComputedStyle(document.querySelector('h1')).color")
        XCTAssertEqual(color as? String, "rgb(20, 30, 40)")
        let width = try await web.evaluateJavaScript("document.images[0].naturalWidth")
        XCTAssertEqual(width as? Int, 70)
        try markup.replacingOccurrences(of: "Report", with: "Saved").write(to: url, atomically: true, encoding: .utf8)
        try await waitForTitle("Saved")
        XCTAssertTrue(web === webView())
        try click(await renderedCenter("View source", in: panel), in: panel)
        let preview = try await renderedCenter("Preview", in: panel, snapshot: "html-source")
        XCTAssertNil(webView())
        try click(preview, in: panel)
        try await waitForTitle("Saved")
    }

    func testHTMLLineLinkOpensSourceAtTheRequestedLine() async throws {
        let root = try directory()
        let url = root.appendingPathComponent("report.htm")
        let text = (1...200).map { $0 == 145 ? "Destination" : "Other line" }.joined(separator: "\n")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let view = FilePreview(file: PreviewFile(url: url, line: 145), cwd: root.path)
            .environment(DesktopPreferences(directory: root)).popupHost().environment(DesktopNavigation())
        let panel = window(view)
        defer { panel.orderOut(nil) }
        let hit = try await renderedCenter("Destination", in: panel)
        XCTAssertEqual(hit.y, 215, accuracy: 50)
        XCTAssertFalse(descendants(of: try XCTUnwrap(panel.contentView)).contains { $0 is WKWebView })
    }

    func testHTMLResourcesStayInsideWorkspaceAndBoundFileReads() async throws {
        let root = try directory().resolvingSymlinksInPath()
        let other = try directory().appendingPathComponent("outside.css")
        try "p {}".write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.css"), withDestinationURL: other)
        try Data(count: 8_000_001).write(to: root.appendingPathComponent("large.png"))
        let assets = HTMLResources(root: root)
        for name in ["alias.css", "large.png"] {
            let result = try await assets.read(XCTUnwrap(URL(string: "azel-preview://local/\(name)")))
            XCTAssertNil(result)
        }
    }
}
