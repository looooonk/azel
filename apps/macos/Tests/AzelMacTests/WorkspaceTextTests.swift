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

extension FilePreviewTests {
    func testFindHandlesRepeatedPrefixesAndLocaleSpecificCaseFolding() {
        let repeated = String(repeating: "abab", count: 70) + "ac"
        let lines = ["", repeated, "aBababAC", "I", "i", "Airport", "the airport", "StraSSe", "École", ""]
        for language in ["en_US", "tr_TR", "az_AZ", "lt_LT"] {
            let locale = Locale(identifier: language)
            for rows in [Array(lines.dropLast(2)), lines] {
                let source = PreviewSource(rows.joined(separator: "\r\n"), ext: "txt", dark: false)
                for word in ["ababac", "baba", "aaa", repeated, "I", "i", "AIR", "iR", "StrAßE", "É", "\r\n"] {
                    let contents = rows.joined(separator: "\r\n")
                    let search = TextQuery(word, locale: locale)
                    XCTAssertEqual(search.firstRange(in: contents),
                                   contents.range(of: word, options: .caseInsensitive, locale: locale))
                    let expected = rows.indices.filter { rows[$0].range(of: word, options: .caseInsensitive, locale: locale) != nil }
                    XCTAssertEqual(source.matchingLines(word, locale: locale), expected, "\(language) \(word)")
                }
            }
        }
    }

    func testASCIIFileSearchChecksBlockEdgesAndRejectsPunctuationLookalikes() throws {
        let locale = Locale(identifier: "en_US")
        let filler = String(repeating: "aBaBaB@_[]^", count: 12)
        for needle in ["C", "abc", "aBaBAc", "A_B", "a\u{7f}b", "`", "{", "~", String(repeating: "Ab", count: 24) + "c"] {
            let search = try XCTUnwrap(ASCIISearch(needle, locale: locale))
            for prefix in 0..<49 {
                let match = String(filler.prefix(prefix)) + needle.uppercased()
                let text = match + filler
                let bytes = Array(("x" + text + "x").utf8)
                for end in [match.utf8.count - 1, match.utf8.count, text.utf8.count] {
                    let reference = String(text.prefix(end))
                    let index = reference.range(of: needle, options: .caseInsensitive, locale: locale)?.lowerBound
                    let expected = index.map { 1 + $0.utf16Offset(in: reference) }
                    let actual = bytes.withUnsafeBufferPointer { search.firstMatch(in: $0, range: 1..<(end + 1)) }
                    XCTAssertEqual(actual, expected, "prefix \(prefix) end \(end) query \(needle)")
                }
            }
        }
    }

    func testPreviewAndSearchAgreeWithFoundationOnLineTerminators() {
        let controls = String((1...31).compactMap { UnicodeScalar($0).map(Character.init) })
        for text in ["", "one", "\r\n\n\r\r\n", "one\rtwo\nthree\r\n", controls,
                     "a\u{85}e\u{301}\u{2028}😊\u{2029}end", "東京\r\n"] {
            let source = text as NSString
            var ranges: [NSRange] = []
            var starts: [Int] = []
            var start = 0
            while start < source.length {
                var end = 0, next = 0
                source.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: start, length: 0))
                starts.append(start)
                ranges.append(NSRange(location: start, length: end - start))
                start = next
            }
            let preview = PreviewSource(text, ext: "txt", dark: true)
            XCTAssertEqual(preview.lineCount, ranges.count)
            if ranges.last.map(NSMaxRange) != source.length { ranges.append(NSRange(location: source.length, length: 0)) }
            XCTAssertEqual(preview.lines.ranges, ranges)
            for offset in 0...source.length {
                var visited: [Int] = []
                WorkspaceText.forEachLine(in: text, startingBefore: offset) { range, _ in visited.append(range.location) }
                XCTAssertEqual(visited, starts.filter { $0 < offset })
            }
        }
    }

    func testFileSearchUsesThePreviewLineBoundaries() async throws {
        let root = try directory()
        for (index, prefix) in ["", "🍂\u{2028}"].enumerated() {
            let text = prefix + "A\u{B}B\r\nC\u{C}D\rE\nFind this\u{C}"
            let source = PreviewSource(text, ext: "txt", dark: false)
            XCTAssertEqual(source.lines.count, 4 + index)
            XCTAssertEqual(source.matchingLines("Find"), [3 + index])
            let url = root.appendingPathComponent("note-\(index).txt")
            try text.write(to: url, atomically: true, encoding: .utf8)
            let hits = await WorkspaceFileSearch.find("Find", roots: [root.path], text: true)
            let hit = try XCTUnwrap(hits.first { $0.url.lastPathComponent == url.lastPathComponent })
            XCTAssertEqual(hit.line, 4 + index)
        }
    }
}
