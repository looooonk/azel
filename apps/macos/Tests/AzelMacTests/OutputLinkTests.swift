import SwiftUI
import XCTest
@testable import AzelMac

final class OutputLinkTests: XCTestCase {
    private func links(_ text: String) -> [TranscriptAsset] {
        let search = OutputLinks(text: text, cwd: "/tmp")
        return search.mayHaveLinks ? search.collect() : []
    }

    func testShortcutReferencesAndEncodedLinksKeepTheirFirstOccurrence() {
        let text = """
        [Slides] followed by [a workbook](Sheets%2EXLSX).

        [Duplicates](./Slides.PPTX) and [a document](Report&#46;pdf)

        [Slides]: Slides.PPTX
        """
        XCTAssertEqual(links(text).compactMap { $0.destination(cwd: "/tmp")?.lastPathComponent },
                       ["Slides.PPTX", "Sheets.XLSX", "Report.pdf"])
        XCTAssertEqual(links("[Latest]\n\n[Latest]: draft.pdf").map(\.address), ["draft.pdf"])
        XCTAssertEqual(links("[Graph](plot%2epdf)").count, 1)
        XCTAssertEqual(links("[Graph](plot&#46;pdf)").count, 1)
    }

    func testWebAndLocalDocumentsSkipCodeAndOrdinaryCitations() {
        let text = """
        Visit [**First**](https://DOCS.GOOGLE.COM/document/d/1/edit).

        <file:///tmp/Book.pages>

        [Ordinary](https://example.com/manual.pdf) [Source](Main.swift)

        `[inline](draft.pdf)`

        ~~~
        [fenced](draft.pdf)
        ~~~
        """
        let result = links(text)
        XCTAssertEqual(result.map(\.address), ["https://DOCS.GOOGLE.COM/document/d/1/edit", "file:///tmp/Book.pages"])
        XCTAssertEqual(result.first?.title, "First")
        XCTAssertTrue(links("[download](javascript:ignored.pdf)").isEmpty)
        XCTAssertTrue(links("[citation](https://docs.google.com.example.com/document/d/2)").isEmpty)
        XCTAssertTrue(links("See [source](https://example.com/app.swift)").isEmpty)
    }
}

extension FilePreviewTests {
    func testRapidReplyEditsShowOnlyTheCurrentDocumentAndClearIt() async throws {
        let root = try directory()
        let store = DesktopStore()
        var message = ChatMessage(id: "response", role: .assistant, text: "[First][note]\n\n[note]: Original.pdf", title: "Azel")
        store.messages = [message]
        var opened: PreviewFile?
        let view = TranscriptView().environment(store).environment(DesktopPreferences(directory: root))
            .environment(\.openTranscriptFile, { opened = $0 })
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        _ = try await renderedCenter("Original.pdf", in: window)
        for index in 0..<12 {
            message.text = "[Document](Discard-\(index).pdf)"
            store.messages = [message]
            try await settle(window, 0.005)
        }
        message.text = "[Finished]\n\n[Finished]: \(root.appendingPathComponent("Final.pdf").absoluteString)"
        store.messages = [message, ChatMessage(id: "end", role: .separator, text: "Took 10s", title: "")]
        let point = try await renderedCenter("Final.pdf", in: window, snapshot: "latest-output-card")
        try click(point, in: window)
        try await settle(window)
        XCTAssertEqual(opened?.url, root.appendingPathComponent("Final.pdf"))
        let labels = try visibleText(in: window).map(\.0)
        XCTAssertFalse(labels.contains { $0.contains("Original") || $0.contains("Discard") }, "\(labels)")
        message.text = "See [source](Store.swift)."
        store.messages = [message]
        _ = try await renderedCenter("source", in: window)
        try await settle(window)
        XCTAssertFalse(try visibleText(in: window).contains { $0.0.contains("Final.pdf") })
    }
}

extension FilePreviewTests {
    func testUnchangedParagraphPicksUpEditedReferenceDestination() async throws {
        let root = try directory()
        let store = DesktopStore()
        var opened: [PreviewFile] = []
        var external: [URL] = []
        let view = TranscriptView().environment(store).environment(DesktopPreferences(directory: root))
            .environment(\.openTranscriptFile, { opened.append($0) })
            .environment(\.openURL, OpenURLAction { url in external.append(url); return .handled })
        let window = window(view, acceptsKeys: true)
        defer { window.orderOut(nil) }
        let file = root.appendingPathComponent("Changed.swift")
        let web = try XCTUnwrap(URL(string: "https://example.com/test"))
        for address in [web.absoluteString, file.absoluteString + "#L5"] {
            let text = "See the [documentation][guide].\n\nMore text.\n\n[guide]: \(address)"
            store.messages = [ChatMessage(id: "dynamic", role: .assistant, text: text, title: "Azel")]
            try await settle(window)
            try click(await renderedCenter("documentation", in: window), in: window)
            try await settle(window)
        }
        XCTAssertEqual(external, [web])
        XCTAssertEqual(opened, [PreviewFile(url: file, line: 5)])
    }
}

extension OutputLinkTests {
    func testStreamedOutputCardsMatchAFullParseAcrossEditsAndReferenceDefinitions() async {
        let scanner = OutputLinks.Scanner()
        let paragraph = String(repeating: "Some text with inline **emphasis**. ", count: 60)
        let head = "[Earlier](First.pdf) and [Later].\n\n" + paragraph + "\n\n"
        let tail = "[Second](Second.pdf) and [Duplicate](./First.pdf).\n\n"
        for (text, cwd) in [
            ("$$x_1$$\n\n" + head + tail, "/tmp"),
            ("$$x_1$$\n\n" + head + tail + "\n\n[PDF](Final.pdf)", "/tmp"),
            ("$$x_1$$\n\n" + head + tail + "\n\n[Later]: Guide.pdf", "/tmp"),
            (head + tail, "/tmp"),
            (head + tail + "[Third](Third.pdf)", "/tmp"),
            (head + tail + "[Absolute](file:///tmp/First.pdf)", "/elsewhere"),
            (head + tail + "[Later]: Reference.pdf", "/elsewhere"),
            (head + tail.replacingOccurrences(of: "Second.pdf", with: "New.pdf"), "/tmp"),
            ("~~~\n" + head + tail + "~~~", "/tmp"),
            (head.replacingOccurrences(of: "First", with: "Other") + tail, "/tmp"),
            ("[Short](Final.pdf)", "/tmp")
        ] {
            let query = OutputLinks(text: text, cwd: cwd)
            let result = await scanner.collect(query)
            XCTAssertEqual(result, query.collect())
        }
    }
}
