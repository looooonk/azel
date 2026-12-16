import Foundation
import XCTest
@testable import AzelMac

final class NativeTextTests: XCTestCase {
    func testJSONStringsKeepTheOriginalByteOffsets() throws {
        let samples = [
            "", "ASCII", String(repeating: "let value = 17\n", count: 12_000),
            String(repeating: "café cafe\u{301} 👩🏽‍💻 日本語 مرحبا\r\ntext\0after\n", count: 500)
        ]
        let data = try JSONSerialization.data(withJSONObject: samples)
        let strings = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String])
        XCTAssertEqual(strings.count, samples.count)
        for (string, original) in zip(strings, samples) {
            let native = string.nativeUTF8
            XCTAssertTrue(native.isContiguousUTF8)
            XCTAssertTrue(native.utf8.elementsEqual(original.utf8))
            XCTAssertTrue(native.nativeUTF8.utf8.elementsEqual(original.utf8))
        }
    }

    func testMixedCaseAutolinksInSavedReplies() throws {
        for prefix in ["summary ", "結果 👁️ "] {
            let text = String(repeating: prefix, count: 400) + "<hTtPs://example.org/path>"
            let data = try JSONSerialization.data(withJSONObject: ["type": "agentMessage", "id": "1", "text": text])
            let item = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? JSONObject)
            var activity = ConversationActivity()
            let message = try XCTUnwrap(activity.message(from: item, cwd: "/workspace"))
            XCTAssertTrue(message.text.utf8.elementsEqual(text.utf8))
            let links = try XCTUnwrap(activity.sources.providers["Cited links"]?.sortedLinks)
            XCTAssertEqual(links.map(\.url.host), ["example.org"])
        }
    }

    func testCitationsKeepNativeRangesInTablesAndNestedCode() throws {
        var provider = SourceProvider(name: "Cited links")
        provider.scanMarkdown("""
        | Guide | Reference |
        | --- | --- |
        | 🧰 [café](https://example.org/guide)\u{301} | [東京][docs] |

        > ~~~sh
        > https://ignored.example/command
        > ~~~

        `https://ignored.example/inline`

        [docs]: https://example.org/docs
        """, cwd: "/workspace")
        let links = provider.sortedLinks
        XCTAssertEqual(links.map(\.url.absoluteString), ["https://example.org/docs", "https://example.org/guide"])
        XCTAssertEqual(links.map(\.title), ["東京", "café"])
    }
}
