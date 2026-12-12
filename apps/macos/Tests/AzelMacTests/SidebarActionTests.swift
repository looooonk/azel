import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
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
                let labels = try visibleText(in: window, snapshot: "sidebar-\(Int(y))-\(label)")
                let hit = try XCTUnwrap(labels.first { $0.0.hasPrefix(label) })
                try click(hit.1, in: window)
                try await settle(window)
                XCTAssertEqual(prefs.isPinned(id), pinned)
            }
        }
    }
}
