import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class WorkspacePresentationTests: XCTestCase {
    func testOpeningProjectAndSearchOverAnExistingChatPreservesPaneBounds() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        store.started = true
        let session = try XCTUnwrap(DesktopSession(["id": "demo", "name": "Check the workspace"], harness: .codex))
        store.sessions = [session]
        store.selected = session
        store.messages = [ChatMessage(id: "reply", role: .assistant, text: "This conversation stays in view.", title: "")]
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let navigation = DesktopNavigation()
        let view = WorkspaceView().environmentObject(store).environmentObject(navigation).environmentObject(prefs)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -12000, y: 0, width: 1180, height: 775),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func settle() async throws {
            try await Task.sleep(for: .milliseconds(210))
            host.layoutSubtreeIfNeeded()
        }
        func editor(_ view: NSView) -> NSView? {
            if view is MessageEditor.Editor { return view }
            return view.subviews.lazy.compactMap(editor).first
        }
        for width: CGFloat in [1180, 720] {
            window.setContentSize(CGSize(width: width, height: 680))
            try await settle()
            let composer = try XCTUnwrap(editor(host))
            let before = composer.convert(composer.bounds, to: nil)
            for sheet in [WorkspaceSheet.createProject, .search] {
                navigation.sheet = sheet
                try await settle()
                let during = composer.convert(composer.bounds, to: nil)
                XCTAssertEqual(during.minX, before.minX, accuracy: 0.5, sheet.id)
                XCTAssertEqual(during.width, before.width, accuracy: 0.5, sheet.id)
                navigation.sheet = nil
                try await settle()
            }
        }
    }

    func testDetailsPopupAndSourcesWithAnAppTool() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        let session = try XCTUnwrap(DesktopSession(["id": "sources", "name": "Review the guide"], harness: .codex))
        store.selected = session
        let state = ThreadViewState()
        state.activity.record(["type": "mcpToolCall", "server": "codex_apps", "tool": "read",
                               "result": ["structuredContent": ["title": "Swift guide",
                                                                "url": "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/"]]])
        store.threadStates[session.id] = state
        let size = CGSize(width: 820, height: 410)
        let navigation = InspectorNavigation()
        navigation.summaryVisible = true
        struct DetailHost: View {
            @ObservedObject var navigation: InspectorNavigation
            var body: some View {
                HStack(alignment: .top, spacing: 0) {
                    InspectorSummary(navigation: navigation).panelSurface().padding(8)
                    if navigation.pages.visible { ConversationInspector(navigation: navigation) }
                    else { Spacer() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(PanelColor.canvas).popupHost()
            }
        }
        var opened: URL?
        let host = NSHostingView(rootView: DetailHost(navigation: navigation).environmentObject(store).environment(\.colorScheme, .dark)
            .environment(\.openURL, OpenURLAction { url in opened = url; return .handled }))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(230))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func click(_ point: CGPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
        }
        func snapshot(_ name: String) throws {
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            add(attachment)
            if let directory = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
                let folder = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            }
        }
        try await settle()
        try snapshot("details-popup")
        try click(CGPoint(x: 125, y: size.height - 115))
        try await settle()
        XCTAssertEqual(navigation.pages.selection, .sources)
        XCTAssertTrue(navigation.summaryVisible)
        try snapshot("source-destinations")
        try click(CGPoint(x: 475, y: size.height - 137))
        XCTAssertEqual(opened?.absoluteString, "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/")
    }
}
