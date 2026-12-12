import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testFolderPickerCanChooseADirectoryLink() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        let link = root.appendingPathComponent("Shortcut", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        var chosen: [URL]?
        let request = FileSelection(folder: root.path) { _ in }
        let window = window(FileBrowser(request: request) { chosen = $0 }, size: CGSize(width: 520, height: 410))
        defer { window.orderOut(nil) }
        try click(await renderedCenter("Shortcut", in: window), in: window)
        try click(await renderedCenter("Choose folder", in: window, where: { $0.y < 90 }), in: window)
        try await settle(window)
        XCTAssertEqual(chosen?.first?.lastPathComponent, "Shortcut")
        XCTAssertEqual(chosen?.first?.resolvingSymlinksInPath(), folder.resolvingSymlinksInPath())
    }

    func testFolderPickerValidatesTypedPathsBeforeChoosing() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("not-a-folder"))
        var choices: [URL] = []
        let request = FileSelection(folder: root.path) { _ in }
        let window = window(FileBrowser(request: request) { choices += $0 ?? [] },
                            size: CGSize(width: 520, height: 410), acceptsKeys: true)
        defer { window.orderOut(nil) }
        let button = try await renderedCenter("Choose folder", in: window, where: { $0.y < 90 })
        func submit(_ path: String) async throws {
            try click(CGPoint(x: 212, y: 343), in: window)
            try await settle(window, 0.1)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText(path, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await settle(window, 0.08)
            try click(button, in: window)
            try await settle(window)
        }
        try await submit("not-a-folder")
        XCTAssertTrue(choices.isEmpty)
        try await submit("absent")
        XCTAssertTrue(choices.isEmpty)
        try await submit("Project")
        XCTAssertEqual(choices.map { $0.resolvingSymlinksInPath() }, [folder.resolvingSymlinksInPath()])
    }

    func testDirectoryLinkInFileTreeExpandsInPlace() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        let link = root.appendingPathComponent("Shortcut", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let note = folder.appendingPathComponent("Record.txt")
        try Data("item".utf8).write(to: note)
        var opened: URL?
        let view = ScrollView { FileTree(directory: root, current: root) { opened = $0 } }
        let window = window(view, size: CGSize(width: 290, height: 300))
        defer { window.orderOut(nil) }
        try click(await renderedCenter("Shortcut", in: window), in: window)
        try await settle(window)
        XCTAssertNil(opened, "A directory link should expand, not open a file tab")
        try click(await renderedCenter("Record.txt", in: window), in: window)
        try await settle(window)
        XCTAssertEqual(opened?.resolvingSymlinksInPath(), note.resolvingSymlinksInPath())
    }

    func testOpeningLargeFileTree() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let root = try directory()
        for i in 0..<4_000 {
            try Data().write(to: root.appendingPathComponent("Module-\(i).swift"))
        }
        let start = ContinuousClock.now
        let view = ScrollView { FileTree(directory: root, current: root) { _ in } }
        let window = window(view, size: CGSize(width: 290, height: 450))
        defer { window.orderOut(nil) }
        try await settle(window, 0.001)
        let scroll = try XCTUnwrap(descendants(of: XCTUnwrap(window.contentView)).compactMap { $0 as? NSScrollView }.first)
        var last = start, gap = ContinuousClock.Duration.zero
        while scroll.contentView.documentRect.height < 90_000, ContinuousClock.now - start < .seconds(10) {
            try await settle(window, 0.005)
            let now = ContinuousClock.now
            gap = max(gap, now - last)
            last = now
        }
        print("PERF tree 4000 entries: \(last - start), maximum UI gap \(gap)")
        XCTAssertGreaterThan(scroll.contentView.documentRect.height, 90_000)
        _ = try await renderedCenter("Module-3.swift", in: window)
    }
}
