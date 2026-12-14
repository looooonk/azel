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

    func testProjectDragFromHoveredIconCanBeCancelled() async throws {
        let notes = try XCTUnwrap(DesktopProject(["id": "notes", "name": "Notes"]))
        let lab = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Lab"]))
        let prefs = DesktopPreferences(directory: try directory())
        let navigation = DesktopNavigation()
        let drag = ProjectDrag()
        let view = VStack(spacing: 1) {
            ForEach([notes, lab]) { project in
                ProjectRow(project: project, sessions: [], hoveredProject: .constant(notes.id), drag: drag)
            }
        }
        .popupHost().hintHost()
        .environment(DesktopStore()).environment(prefs).environment(navigation)
        let window = window(view, size: CGSize(width: 240, height: 180), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let icon = CGPoint(x: 16, y: 165)
        try await dragProject(in: window, from: icon, to: CGPoint(x: 60, y: 127)) {
            XCTAssertEqual(drag.source, notes.id)
            XCTAssertEqual(drag.target, .init(id: lab.id, placement: .after))
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            NSApp.sendEvent(escape)
            XCTAssertNil(drag.source)
            XCTAssertNil(drag.target)
        }
        try await dragProject(in: window, from: icon, to: CGPoint(x: 60, y: 90)) {
            XCTAssertEqual(drag.source, notes.id)
            XCTAssertNil(drag.target)
        }
        XCTAssertNil(drag.source)
        XCTAssertTrue(navigation.expandedProjects.isEmpty)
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

        let navigation = DesktopNavigation()
        let root = ProjectSidebar().popupHost().hintHost().environment(prefs).environment(store).environment(navigation)
        let window = window(root, size: CGSize(width: 260, height: 415), acceptsKeys: true)
        defer { window.orderOut(nil) }

        let start = try await renderedCenter("Notes", in: window)
        let target = try center("Graphs", in: window)
        try await dragProject(in: window, from: start, to: CGPoint(x: target.x, y: target.y - 7), snapshot: "drag-target")
        XCTAssertTrue(navigation.expandedProjects.isEmpty)
        try await waitForMove(first: ids[2], in: store)
        try await settle(window)
        _ = try visibleText(in: window, snapshot: "drag-after")
        XCTAssertEqual(store.projects.map(\.name), ["Archive", "Graphs", "Notes", "Lab"])
        XCTAssertEqual(prefs.projectGroups(store.projects).flatMap(\.projects), store.projects)
        let restored = DesktopPreferences(directory: home)
        XCTAssertTrue(restored.isPinned(ids[0]))
        XCTAssertEqual(restored.sidebarOptions.assignment[ids[0]], "Research")

        // An ordinary click still expands the project. Drag it back by the empty part of its header.
        let notes = try center("Notes", in: window)
        try click(notes, in: window)
        try await settle(window)
        XCTAssertTrue(navigation.expandedProjects.contains(ids[0]))
        let archive = try center("Archive", in: window)
        try await dragProject(in: window, from: CGPoint(x: 160, y: notes.y),
                              to: CGPoint(x: archive.x, y: archive.y + 7), snapshot: "drag-up")
        try await waitForMove(first: ids[0], in: store)
        XCTAssertTrue(navigation.expandedProjects.contains(ids[0]))
        XCTAssertEqual(store.projects.map(\.name), ["Notes", "Archive", "Graphs", "Lab"])
        XCTAssertFalse(prefs.isPinned(ids[0]))
        XCTAssertNil(prefs.sidebarOptions.assignment[ids[0]])
        XCTAssertEqual(store.projects.first?.color, "#037abc")
    }

    private func waitForMove(first: String, in store: DesktopStore) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while store.projects.first?.id != first, store.notice == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.projects.first?.id, first)
    }

    // Start with the press on the rendered header, so this also tests hit testing and drag initiation.
    private func dragProject(in window: NSWindow, from start: CGPoint, to end: CGPoint,
                             snapshot: String? = nil, beforeRelease: () throws -> Void = {}) async throws {
        let middle = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let events: [(NSEvent.EventType, CGPoint)] = [(.leftMouseDown, start), (.leftMouseDragged, middle),
                                                      (.leftMouseDragged, end), (.leftMouseUp, end)]
        for (type, point) in events {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            NSApp.postEvent(event, atStart: true)
            let queued = try XCTUnwrap(NSApp.nextEvent(matching: NSEvent.EventTypeMask(rawValue: 1 << type.rawValue),
                until: .distantPast, inMode: .default, dequeue: true))
            NSApp.sendEvent(queued)
            try await settle(window, 0.04)
            if type == .leftMouseDragged, point == end {
                if let snapshot { _ = try visibleText(in: window, snapshot: snapshot) }
                try beforeRelease()
            }
        }
    }
}
