import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testPointingHandTracksOnlyClickableTextWithAndWithoutCommand() async throws {
        let folder = try directory()
        let view = TranscriptMarkdown(text: "See [docs](https://example.com) or [source](Main.swift:32) here.", cwd: folder.path)
            .environment(DesktopPreferences(directory: folder))
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        let text = try XCTUnwrap(descendants(of: host).compactMap { $0 as? DocumentTextView }.first)
        let layout = try XCTUnwrap(text.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        let original = NSCursor.current
        defer { original.set() }

        func hover(_ label: String, flags: NSEvent.ModifierFlags) throws -> NSCursor {
            let range = NSRange(try XCTUnwrap(text.string.range(of: label)), in: text.string)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            let point = CGPoint(x: text.textContainerOrigin.x + rect.midX, y: text.textContainerOrigin.y + rect.midY)
            let event = try XCTUnwrap(NSEvent.enterExitEvent(
                with: .cursorUpdate, location: text.convert(point, to: nil), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
            text.cursorUpdate(with: event)
            return NSCursor.current
        }

        for flags: NSEvent.ModifierFlags in [[], .command] {
            XCTAssertEqual(try hover("docs", flags: flags), .pointingHand)
            XCTAssertEqual(try hover("or", flags: flags), .iBeam)
            XCTAssertEqual(try hover("source", flags: flags), .pointingHand)
            XCTAssertEqual(try hover("here", flags: flags), .iBeam)
        }
    }

    func testLineLinksKeepColumnsOutOfPathsAndLeaveOtherSchemesAlone() throws {
        let root = try directory()
        let source = root.appendingPathComponent("Reader.swift")
        try "let a = 1".write(to: source, atomically: true, encoding: .utf8)
        let linked = PreviewFile(url: source, line: 37)
        for address in [
            "Reader.swift:37", "Reader.swift:37:9", "./Reader.swift:37:9",
            source.path + ":37:9", source.absoluteString + ":37:9",
            "Reader.swift#L37-L51", "Reader.swift#l37c4", "Reader.swift:1:2#L37", "Reader.swift:37?x=2"
        ] {
            let url = try XCTUnwrap(TranscriptAsset(address: address).destination(cwd: root.path), address)
            XCTAssertEqual(PreviewFile(url: url), linked, address)
        }

        for name in ["README", "Makefile", "Dockerfile", "Justfile", "File.name.swift"] {
            let url = try XCTUnwrap(TranscriptAsset.linkURL(name + ":37:5", cwd: root.path))
            XCTAssertTrue(url.isFileURL)
            XCTAssertEqual(PreviewFile(url: url), PreviewFile(url: root.appendingPathComponent(name), line: 37))
        }
        let numbered = root.appendingPathComponent("Reader.swift:37")
        try "literal".write(to: numbered, atomically: true, encoding: .utf8)
        let literal = try XCTUnwrap(TranscriptAsset.path(numbered.lastPathComponent).destination(cwd: root.path))
        XCTAssertEqual(PreviewFile(url: literal).url, numbered)
        XCTAssertNil(PreviewFile(url: literal).line)
        let lineInNumbered = PreviewFile(url: URL(fileURLWithPath: numbered.path + ":4"))
        XCTAssertEqual(lineInNumbered, PreviewFile(url: numbered, line: 4))
        let web = "https://example.com:8080/path:5#L10"
        XCTAssertEqual(TranscriptAsset(address: web).destination(cwd: root.path)?.absoluteString, web)
        for address in ["tel:5551234", "data:123", "mailto:report@example.com", "plugin://thing"] {
            XCTAssertNil(TranscriptAsset(address: address).destination(cwd: root.path))
        }
    }

    func testClickingRelativeSourcePositionFromProseAndCitation() async throws {
        let folder = try directory()
        let text = """
        Check [the parser](Parse.swift:61:7) for details.

        :codex-file-citation{path="Main.swift:32:8" title="Main file"}
        """
        var opened: [PreviewFile] = []
        var external: [URL] = []
        let view = TranscriptMarkdown(text: text, cwd: folder.path, rendersFileCitations: true)
            .environment(DesktopPreferences(directory: folder))
            .environment(\.openTranscriptFile, { opened.append($0) })
            .environment(\.openURL, OpenURLAction { url in external.append(url); return .handled })
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        for label in ["the parser", "Main file"] {
            try click(await renderedCenter(label, in: window), in: window)
            try await settle(window)
        }
        XCTAssertTrue(external.isEmpty)
        XCTAssertEqual(opened, [PreviewFile(url: folder.appendingPathComponent("Parse.swift"), line: 61),
                                PreviewFile(url: folder.appendingPathComponent("Main.swift"), line: 32)])
    }
}

extension FilePreviewTests {
    func testSourceInspectorOpensTranscriptLineLinksInANarrowPanel() async throws {
        let cwd = try directory()
        var sources = ConversationSources()
        sources.record(["type": "agentMessage", "text": """
            See [the parser](Reader.swift#L61) for details.
            :codex-file-citation{path="Main.swift:32:8" title="Main file"}
            """], cwd: cwd.path)
        var opened: [PreviewFile] = []
        let view = InspectorSources(action: .constant(nil), sources: sources, provider: .constant(nil))
            .environment(DesktopPreferences(directory: cwd))
            .environment(\.openTranscriptFile, { opened.append($0) })
        let window = window(view, size: CGSize(width: 328, height: 390), acceptsKeys: true)
        defer { window.orderOut(nil) }
        for label in ["the parser", "Main file"] {
            try click(await renderedCenter(label, in: window, snapshot: "narrow-sources"), in: window)
            try await settle(window)
        }
        XCTAssertEqual(opened, [PreviewFile(url: cwd.appendingPathComponent("Reader.swift"), line: 61),
                                PreviewFile(url: cwd.appendingPathComponent("Main.swift"), line: 32)])
    }
}
