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

        // Send a real pasteboard payload through SwiftUI's AppKit drop destination.
        let root = ProjectSidebar().environment(prefs).environment(store).environment(DesktopNavigation())
        let window = window(root, size: CGSize(width: 260, height: 415))
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        let info = ProjectDropInfo()
        defer { info.draggingPasteboard.releaseGlobally() }
        info.draggingDestinationWindow = window
        let center = try await renderedCenter("Graphs", in: window)
        info.draggingLocation = CGPoint(x: center.x, y: center.y - 7)
        info.draggingPasteboard.setData(Data(ids[0].utf8), forType: .init(ProjectDrag.type.identifier))
        let destination = try XCTUnwrap(descendants(of: host).first {
            !$0.registeredDraggedTypes.isEmpty && $0.convert($0.bounds, to: nil).contains(info.draggingLocation)
        })
        XCTAssertEqual(destination.draggingEntered(info), .move)
        XCTAssertEqual(destination.draggingUpdated(info), .move)
        try await settle(window)
        _ = try visibleText(in: window, snapshot: "drag-target")
        XCTAssertTrue(destination.prepareForDragOperation(info))
        XCTAssertTrue(destination.performDragOperation(info))
        let deadline = ContinuousClock.now + .seconds(5)
        while store.projects.first?.id == ids[0], store.notice == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try await settle(window)
        _ = try visibleText(in: window, snapshot: "drag-after")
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

@MainActor
private final class ProjectDropInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .move
    var draggingLocation = NSPoint.zero
    var draggedImageLocation = NSPoint.zero
    var draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSource: Any? { draggingDestinationWindow?.contentView }
    var draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight = NSSpringLoadingHighlight.none
    nonisolated var draggedImage: NSImage? { nil }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop: ObjCBool = false
        for item in draggingPasteboard.pasteboardItems ?? [] {
            block(NSDraggingItem(pasteboardWriter: item), 0, &stop)
        }
    }
}
