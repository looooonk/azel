import Foundation
import XCTest
@testable import AzelMac

final class WorkspaceSearchTests: XCTestCase {
    func testDuplicateRootsDoNotUseUpTheResultLimitOrHideOtherProjects() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        for folder in [first, second] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<60 {
                try "Text\r\nHit".write(to: folder.appendingPathComponent("fixture-\(index).markdown"), atomically: false, encoding: .utf8)
            }
        }
        for text in [false, true] {
            let hits = await WorkspaceFileSearch.find(text ? "hit" : "fixture", roots: [first.path, first.path, second.path], text: text)
            XCTAssertEqual(hits.count, 100)
            XCTAssertEqual(Set(hits.map(\.url)).count, 100)
            XCTAssertTrue(hits.contains { $0.url.deletingLastPathComponent().lastPathComponent == "second" })
            if text { XCTAssertTrue(hits.allSatisfy { $0.line == 2 && $0.context == "Hit" }) }
        }
    }

    func testRecentSearchRetainsTheHundredNewestMatches() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<440 {
            let url = root.appendingPathComponent("\(index).txt")
            try Data().write(to: url)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_740_000_000 + index))],
                                      ofItemAtPath: url.path)
        }
        let hits = await WorkspaceFileSearch.find("", roots: [root.path], text: false)
        XCTAssertEqual(hits.map(\.context), (340..<440).reversed().map { "\($0).txt" })
    }
}
