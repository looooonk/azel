import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

private struct TestPicker: View {
    @State var color = "#12abcd"
    let changed: (String) -> Void

    var body: some View {
        ProjectAppearancePicker(icon: .constant("folder"), color: $color)
            .environment(\.desktopMotion, nil)
            .onChange(of: color) { _, value in changed(value) }
    }
}

extension FilePreviewTests {
    func testProjectColorPlaneAndHexEntry() async throws {
        var color = "#12abcd"
        let picker = TestPicker { color = $0 }
        let window = window(picker, size: CGSize(width: 314, height: 260))
        defer { window.orderOut(nil) }
        try await settle(window)
        let fields = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }
        let hex = try XCTUnwrap(fields.first { $0.stringValue == "#12ABCD" })
        let frame = hex.convert(hex.bounds, to: nil)
        try click(CGPoint(x: frame.midX, y: frame.midY), in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("02f79A", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await settle(window)
        XCTAssertEqual(color, "#02f79a")
        XCTAssertEqual(RGB(NSColor(ProjectPalette.color(color))).hex, color)
        try click(CGPoint(x: frame.minX - 13, y: frame.midY), in: window)
        try await settle(window)
        try click(CGPoint(x: 120, y: 110), in: window)
        try await settle(window)
        _ = try visibleText(in: window, snapshot: "custom-project-color")
        XCTAssertNotEqual(color, "#02f79a")
        XCTAssertNotNil(RGB(hex: color))
        XCTAssertEqual(hex.stringValue, color.uppercased())
    }

    func testProjectMoveAcrossSectionsPersistsInSharedCatalog() async throws {
        guard let helpers = ProcessInfo.processInfo.environment["AZEL_DESKTOP_HELPERS"] else {
            throw XCTSkip("Requires the desktop helper")
        }
        let home = try directory()
        let prefs = DesktopPreferences(directory: home)
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: helpers).appendingPathComponent("azel-desktop-server"),
                        arguments: [], environment: ["AZEL_HOME": home.path, "HOME": home.path, "CODEX_HOME": home.path])
        }
        defer { store.shutdown() }
        for name in ["Notes", "Lab", "Archive", "Graphs"] {
            try await store.saveProject(nil, name: name, roots: [], icon: "folder", color: "#037abc")
        }
        let ids = store.projects.map(\.id)
        XCTAssertEqual(ids.count, 4)
        prefs.sidebarOptions.sections = ["Research"]
        prefs.sidebarOptions.assignment[ids[1]] = "Research"
        prefs.sidebarOptions.assignment[ids[3]] = "Research"
        prefs.togglePin(ids[3])
        await store.moveProject(ids[0], relativeTo: ids[3], placement: .after, prefs: prefs)
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.projects.map(\.name), ["Archive", "Graphs", "Notes", "Lab"])
        XCTAssertEqual(prefs.projectGroups(store.projects).flatMap(\.projects), store.projects)
        let restored = DesktopPreferences(directory: home)
        XCTAssertTrue(restored.isPinned(ids[0]))
        XCTAssertEqual(restored.sidebarOptions.assignment[ids[0]], "Research")
        await store.moveProject(ids[0], relativeTo: ids[2], placement: .before, prefs: prefs)
        XCTAssertEqual(store.projects.map(\.name), ["Notes", "Archive", "Graphs", "Lab"])
        XCTAssertFalse(prefs.isPinned(ids[0]))
        XCTAssertNil(prefs.sidebarOptions.assignment[ids[0]])
        XCTAssertEqual(store.projects.first?.color, "#037abc")
    }
}
