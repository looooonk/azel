import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

final class FilePerformanceTests: XCTestCase {
    func testLoadingShortPreviews() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let text = String(repeating: "A plain text document with a few hundred lines.\n", count: 300)
        for (ext, source) in [("txt", text), ("log", text), ("swift", String(repeating: "let count = items.count\n", count: 120))] {
            let start = ContinuousClock.now
            for i in 0..<8 {
                autoreleasepool {
                    let document = PreviewSource(source + String(i), ext: ext, dark: true)
                    XCTAssertEqual(document.text, source + String(i))
                }
            }
            print("PERF 8 \(ext) previews in \(ContinuousClock.now - start)")
        }
    }

    func testWorkspaceContentSearch() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let text = String(repeating: "let value = current.replacingOccurrences(of: word, with: replacement)\r\n",
                          count: 2_700)
        for i in 0..<300 {
            let note = i.isMultiple(of: 3) ? "Found the Target in \(i)" : "Other words"
            try (text + note).write(to: root.appendingPathComponent("Search-\(i).swift"), atomically: false, encoding: .utf8)
        }
        for query in ["missing", "tArGet"] {
            let start = ContinuousClock.now
            let hits = await WorkspaceFileSearch.find(query, roots: [root.path], text: true)
            print("PERF content search 300 files for '\(query)' in \(ContinuousClock.now - start)")
            XCTAssertEqual(hits.count, query == "missing" ? 0 : 100)
            XCTAssertTrue(hits.allSatisfy { $0.line == 2_701 && $0.context.hasPrefix("Found the Target") })
        }
    }

    func testRecentFileSearch() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        for i in 0..<40 {
            let folder = root.appendingPathComponent("Folder\(i)", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for j in 0..<100 {
                try "Line \(j)\n".write(to: folder.appendingPathComponent("note-\(j).txt"), atomically: false, encoding: .utf8)
            }
        }
        for query in ["", "missing", "note-7"] {
            let start = ContinuousClock.now
            let hits = await WorkspaceFileSearch.find(query, roots: [root.path], text: false)
            print("PERF search 4k files for '\(query)' in \(ContinuousClock.now - start)")
            XCTAssertEqual(hits.count, query == "missing" ? 0 : 100)
        }
    }
}

extension FilePreviewTests {
    func testOpeningDeepFileLink() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let count = max(100, min(100_000, Int(env["AZEL_PERF_LINES"] ?? "") ?? 100_000))
        let root = try directory()
        let file = root.appendingPathComponent("results.txt")
        let body = String(repeating: "Example row of output.\r\n", count: count - 50) + "Matching line\r\n"
            + String(repeating: "Remaining lines.\r\n", count: 49)
        try body.write(to: file, atomically: true, encoding: .utf8)
        let prefs = DesktopPreferences(directory: root)
        let view = FilePreview(file: PreviewFile(url: file, line: count - 49), cwd: root.path).environment(prefs)
        let start = ContinuousClock.now
        let window = window(view, size: CGSize(width: 500, height: 600))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        let deadline = start + .seconds(12)
        repeat {
            try await settle(window, 0.005)
            let rows = descendants(of: host).compactMap { $0 as? DocumentTextView }
            if let line = rows.first(where: { $0.string == "Matching line" && !$0.visibleRect.isEmpty }) {
                print("PERF opened deep link in \(count) lines in \(ContinuousClock.now - start), \(rows.count) native rows")
                XCTAssertEqual(line.convert(line.bounds, to: host).midY, host.bounds.midY, accuracy: 60)
                return
            }
        } while ContinuousClock.now < deadline
        XCTFail("The file did not reveal the matching row")
    }
}
