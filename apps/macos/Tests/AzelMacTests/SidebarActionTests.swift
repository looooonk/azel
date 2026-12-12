import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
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
            ProjectRow(project: project, sessions: [], hoveredProject: .constant(nil))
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
        let view = ProjectRow(project: project, sessions: [], hoveredProject: .constant(nil))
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
