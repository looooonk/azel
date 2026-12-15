import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testTruncatedChatTitlesStayCenteredBesideHarnessMarks() async throws {
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: try directory())
        let rows = try Harness.allCases.map { harness in
            try XCTUnwrap(DesktopSession(["id": "running", "name": "Mac App Session and TPS updates in Azel",
                                         "status": ["type": "active"]], harness: harness))
        }
        store.selected = rows.first
        let view = VStack(spacing: 0) {
            ForEach(rows) { row in ChatRow(session: row) }
        }.environment(store).environment(prefs).environment(DesktopNavigation()).environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 224, height: 29 * rows.count), backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window)
        let image = try bitmap(in: window)
        let height = image.pixelsHigh / rows.count

        // Compare the ink of the icon and title, excluding the spinner and selection background.
        func centerY(row: Int, columns: Range<Int>) throws -> Int {
            let ink = (0..<height).filter { y in
                columns.contains { x in
                    let color = image.colorAt(x: x, y: row * height + y)?.usingColorSpace(.sRGB)
                    return (color?.redComponent ?? 0) > 0.35
                }
            }
            return try (XCTUnwrap(ink.first) + XCTUnwrap(ink.last)) / 2
        }
        for index in rows.indices {
            let mark = try centerY(row: index, columns: 18..<42)
            let title = try centerY(row: index, columns: 54..<300)
            XCTAssertEqual(mark, title, accuracy: 5, rows[index].harness.title)
        }
    }

    func testSidebarPreservesElasticOffsetsThroughLayout() async throws {
        let store = DesktopStore()
        store.projects = (1...12).compactMap { DesktopProject(["id": "p\($0)", "name": "Project \($0)"]) }
        store.sessions = (1...26).compactMap { DesktopSession(["id": "c\($0)", "name": "Chat \($0)"], harness: .codex) }
        let prefs = DesktopPreferences(directory: try directory())
        let view = ProjectSidebar().environment(store).environment(prefs).environment(DesktopNavigation())
        let panel = window(view, size: CGSize(width: 238, height: 340))
        defer { panel.orderOut(nil) }
        try await settle(panel)
        let host = try XCTUnwrap(panel.contentView)
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }.first)
        scroll.scrollerStyle = .legacy
        try await settle(panel)
        let clip = scroll.contentView
        XCTAssertGreaterThan(clip.documentRect.height, clip.bounds.height)
        XCTAssertEqual(clip.bounds.width, scroll.bounds.width, accuracy: 0.5)
        // Replay the clipping bounds of an upward pull and its return. The sidebar
        // must let AppKit finish each frame even when the project list refreshes.
        for y: CGFloat in [40, 0, -10, -25, -40, -31, -18, -7, -2, 0] {
            clip.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            if y == -40 { store.projects.reverse() }
            try await settle(panel, 0.025)
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
        }
    }

    func testBothSidebarNewChatButtonsStartOutsideTheCurrentProject() async throws {
        let store = DesktopStore()
        let navigation = DesktopNavigation()
        let prefs = DesktopPreferences(directory: try directory())
        let size = CGSize(width: 188, height: 320)
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Research"]))
        let view = ProjectSidebar().environment(store).environment(prefs).environment(navigation)
        let window = window(view, size: size)
        defer { window.orderOut(nil) }
        try await settle(window)

        let recents = try center("Recents", in: window, snapshot: "sidebar-recents-actions")
        let compose = CGPoint(x: size.width - 22, y: recents.y)
        let top = try center("New chat", in: window)
        for point in [compose, top] {
            store.newChat(in: project)
            let focus = navigation.composerFocus
            try click(point, in: window)
            try await settle(window)
            XCTAssertNil(store.draftProjectID)
            XCTAssertEqual(store.cwd, prefs.defaultDirectory)
            XCTAssertEqual(navigation.composerFocus, focus + 1)
        }
    }

    func testPinFromContextMenuWithHiddenRowActions() async throws {
        let store = DesktopStore()
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Research"]))
        let chat = try XCTUnwrap(DesktopSession(["id": "notes", "name": "Notes"], harness: .codex))
        store.projects = [project]
        store.sessions = [chat]
        store.sessionIndex[chat.id] = chat
        let prefs = DesktopPreferences(directory: try directory())
        let view = VStack(spacing: 0) {
            ProjectRow(project: project, sessions: [], hoveredProject: .constant(nil), drag: ProjectDrag())
            ChatRow(session: chat)
        }
        .frame(width: 240)
        .frame(width: 540, height: 320, alignment: .topLeading)
        .popupHost().environment(store).environment(prefs).environment(DesktopNavigation())
        .environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 540, height: 320))
        defer { window.orderOut(nil) }
        try await settle(window)
        for (id, y) in [(project.id, CGFloat(305)), (chat.id, CGFloat(275))] {
            for pinned in [true, false] {
                try rightClickTestWindow(window, at: CGPoint(x: 120, y: y))
                try await settle(window)
                let label = pinned ? "Pin" : "Unpin"
                let hit = try center(label, in: window, snapshot: "sidebar-\(Int(y))-\(label)")
                try click(hit, in: window)
                try await settle(window)
                XCTAssertEqual(prefs.isPinned(id), pinned)
            }
        }
    }
}

extension FilePreviewTests {
    func testProjectSectionsRemainUsableWhenTheListIsLong() async throws {
        let store = DesktopStore()
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Research"]))
        store.projects = [project]
        let prefs = DesktopPreferences(directory: try directory())
        prefs.sidebarOptions.sections = (1...35).map { "Project group \($0)" }
        prefs.sidebarOptions.assignment[project.id] = "Project group 35"
        let view = ProjectRow(project: project, sessions: [], hoveredProject: .constant(nil), drag: ProjectDrag())
            .frame(width: 240)
            .frame(width: 720, height: 480, alignment: .topLeading)
            .popupHost().environment(store).environment(prefs).environment(DesktopNavigation())
            .environment(\.desktopMotion, nil)
        let window = window(view, size: CGSize(width: 720, height: 480))
        defer { window.orderOut(nil) }
        try await settle(window)
        try rightClickTestWindow(window, at: CGPoint(x: 120, y: 465))
        try await settle(window)
        let actions = try visibleText(in: window, snapshot: "project-context")
        XCTAssertTrue(actions.contains { $0.0.contains("Remove local project") })
        let section = try XCTUnwrap(actions.first { $0.0.contains("Section") })
        try click(section.1, in: window)
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "project-sections")
        XCTAssertTrue(labels.contains { $0.0.contains("Project group 35") })
        let create = try XCTUnwrap(labels.first { $0.0.contains("New section") })
        try click(create.1, in: window)
        try await settle(window)
        let fields = descendants(of: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }
        XCTAssertTrue(fields.contains { $0.placeholderString == "Section name" })
    }
}

extension FilePreviewTests {
    func testSingleSectionChoiceFitsItsOwnSurface() async throws {
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Research", "roots": ["/tmp"]]))
        let store = DesktopStore()
        store.projects = [project]
        let size = CGSize(width: 720, height: 480)
        let view = ProjectRow(project: project, sessions: [], hoveredProject: .constant(project.id), drag: ProjectDrag())
            .frame(width: 240).frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(store).environment(DesktopPreferences(directory: try directory()))
            .environment(DesktopNavigation()).environment(\.desktopMotion, nil)
        let window = window(view, size: size)
        defer { window.orderOut(nil) }
        try await settle(window)
        try click(CGPoint(x: 205, y: 465), in: window)
        let section = try await renderedCenter("Section", in: window)
        try click(section, in: window)
        let choice = try await renderedCenter("New section", in: window, snapshot: "project-single-section")
        XCTAssertEqual(choice.y, section.y, accuracy: 5)
        // A click below the single choice should land on the dismiss backdrop.
        try click(CGPoint(x: choice.x, y: choice.y - 46), in: window)
        try await settle(window)
        XCTAssertTrue(try visibleText(in: window, matching: "Remove local project").isEmpty)
    }
}
