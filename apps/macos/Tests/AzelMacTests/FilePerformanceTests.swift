import Foundation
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
