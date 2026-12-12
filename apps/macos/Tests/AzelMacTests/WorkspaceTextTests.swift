import Foundation
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testFilePreviewAndWorkspaceSearchAgreeForUnicodeFilesAndSkipBinaryData() async throws {
        let root = try directory()
        let title = "✈️ heading\r\n東京\rRésultat 😊\nlast line\n"
        let variants: [([UInt8], String.Encoding)] = [
            ([], .utf8), ([0xef, 0xbb, 0xbf], .utf8),
            ([0xff, 0xfe], .utf16LittleEndian), ([0xfe, 0xff], .utf16BigEndian),
            ([0xff, 0xfe, 0, 0], .utf32LittleEndian), ([0, 0, 0xfe, 0xff], .utf32BigEndian)
        ]
        for (index, variant) in variants.enumerated() {
            let url = root.appendingPathComponent("table\(index).tsv")
            let bytes = try XCTUnwrap(title.data(using: variant.1))
            try (Data(variant.0) + bytes).write(to: url)
            let decoded = try PreviewSource.read(url)
            XCTAssertEqual(decoded, title)
            let source = PreviewSource(decoded, ext: "tsv", dark: false)
            XCTAssertEqual(source.lineText(at: 2), "Résultat 😊")
            XCTAssertEqual(source.matchingLines("RÉSULTAT"), [2])
        }
        let binary = [Data("Résultat\0".utf8), Data([0xff, 0xfe, 65]),
                      try XCTUnwrap("Résultat\0abc".data(using: .utf16)), Data([0, 0, 0xfe, 0xff, 65])]
        for (index, data) in binary.enumerated() {
            let url = root.appendingPathComponent("binary\(index).txt")
            try data.write(to: url)
            XCTAssertThrowsError(try PreviewSource.read(url))
        }
        let hits = await WorkspaceFileSearch.find("résultat", roots: [root.path], text: true)
        XCTAssertEqual(hits.count, variants.count)
        XCTAssertTrue(hits.allSatisfy { $0.line == 3 && $0.context == "Résultat 😊" })
    }
}

extension FilePreviewTests {
    func testDiffDoesNotClaimNoChangesForUnicodeFilesGitTreatsAsBinary() throws {
        let root = try directory()
        let file = root.appendingPathComponent("notes.txt")
        _ = try WorkspaceChanges.git(root.path, ["init", "-q"])
        try "old\n".write(to: file, atomically: true, encoding: .utf16)
        _ = try WorkspaceChanges.git(root.path, ["add", "notes.txt"])
        let preview = PreviewFile(url: file)
        let clean = try PreviewDiff.load(file: preview, scope: .unstaged, dark: false)
        XCTAssertEqual(clean.before.text, "old\n")
        XCTAssertTrue(clean.hunks.isEmpty)
        try "new\n".write(to: file, atomically: true, encoding: .utf16)
        XCTAssertThrowsError(try PreviewDiff.load(file: preview, scope: .unstaged, dark: false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("text diff"))
        }
    }
}
