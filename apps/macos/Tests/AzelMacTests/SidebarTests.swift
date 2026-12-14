import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class SidebarTests: XCTestCase {
    func testChatHoverElapsedUsesOneCompactUnit() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        for (seconds, label) in [(0, "now"), (59, "now"), (60, "1m"), (3_599, "59m"),
                                 (6_100, "1h"), (4 * 86_400, "4d")] {
            XCTAssertEqual(ChatRow.elapsed(since: now.addingTimeInterval(-Double(seconds)), at: now), label)
        }
    }

    func testPriorityRowsShowAssignedProjectBesideTheTitle() async throws {
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let nav = DesktopNavigation()
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Research"]))
        store.projects = [project]
        let chat = try XCTUnwrap(DesktopSession(["id": "notes", "name": "Notes", "preview": "Daily summary"], harness: .codex))
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 230, height: 50), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func trailingText(assigned: Bool, priority: Bool) async throws -> Data {
            var session = chat
            session.projectID = assigned ? project.id : nil
            host.rootView = AnyView(ChatRow(session: session, preview: priority).frame(width: 230, height: 50)
                .environment(store).environment(prefs).environment(nav))
            try await settle(host, in: window)
            if assigned && priority { try snapshot(host, name: "priority-chat") }
            let trailing = CGRect(x: 115, y: 0, width: 115, height: 50)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: trailing))
            host.cacheDisplay(in: trailing, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let withProject = try await trailingText(assigned: true, priority: true)
        let withoutProject = try await trailingText(assigned: false, priority: true)
        XCTAssertNotEqual(withProject, withoutProject)
        let regularAssigned = try await trailingText(assigned: true, priority: false)
        let regularUnassigned = try await trailingText(assigned: false, priority: false)
        XCTAssertEqual(regularAssigned, regularUnassigned)
    }

    func testTurnFinishingInAnotherChatMarksItAndItsProjectUnreadUntilOpened() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Lab", "icon": "flask",
                                                    "members": [["harness": "codex", "threadId": "background"]]]))
        let open = try XCTUnwrap(DesktopSession(["id": "open", "name": "Open"], harness: .codex))
        let background = try XCTUnwrap(DesktopSession(["id": "background", "name": "Background"], harness: .codex))
        for chat in [open, background] { store.sessionIndex[chat.id] = chat }
        store.projects = [project]
        store.selected = open
        store.rebuildSessions()
        func finish(_ thread: String) {
            for method in ["turn/started", "turn/completed"] {
                store.receive(["method": method, "params": ["threadId": thread, "turn": ["id": "t"]]], from: .codex)
            }
        }
        finish("open")
        finish("subagent")
        XCTAssertTrue(store.unread.isEmpty, "The open chat and chats outside the sidebar stay read.")
        finish("background")
        XCTAssertEqual(store.unread, [background.id])

        let host = NSHostingView(rootView: AnyView(EmptyView()))
        let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 240, height: 30), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        /// The color at the center of the spinner's place, the trailing 10 points inside the row's trailing padding.
        func trailingMark(_ row: some View, padding: CGFloat) async throws -> NSColor {
            host.rootView = AnyView(row.frame(width: 240, height: 30).environment(store).environment(prefs)
                .environment(DesktopNavigation()).environment(\.colorScheme, .dark))
            try await settle(host, in: window)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let color = bitmap.colorAt(x: Int((240 - padding - 5) * scale), y: Int(15 * scale))
            return try XCTUnwrap(color?.usingColorSpace(.sRGB))
        }
        // The accent as this host draws it, through the same color management as the rows.
        let accent = try await trailingMark(prefs.accent, padding: 9)
        func assertAccent(_ color: NSColor, _ expected: Bool, _ row: String) {
            let distance = max(abs(color.redComponent - accent.redComponent), abs(color.greenComponent - accent.greenComponent),
                               abs(color.blueComponent - accent.blueComponent))
            XCTAssertEqual(distance < 0.08, expected, "\(row): \(color) against the accent \(accent)")
        }
        let chatRow = ChatRow(session: try XCTUnwrap(store.sessionIndex[background.id]))
        let projectRow = ProjectRow(project: project, sessions: store.sessions.filter { $0.projectID == project.id },
                                    hoveredProject: .constant(nil), drag: ProjectDrag())
        try await assertAccent(trailingMark(chatRow, padding: 9), true, "chat row")
        try await assertAccent(trailingMark(projectRow, padding: 8), true, "project row")

        // Resumed chats open without reading their history from a runtime.
        for chat in [open, background] {
            let state = ThreadViewState()
            state.resumed = true
            store.threadStates[chat.id] = state
        }
        store.open(background)
        XCTAssertTrue(store.unread.isEmpty, "Opening the chat reads its finished turn.")
        try await assertAccent(trailingMark(chatRow, padding: 9), false, "read chat row")
        try await assertAccent(trailingMark(projectRow, padding: 8), false, "read project row")

        store.open(open)
        finish("background")
        XCTAssertEqual(store.unread, [background.id])
        store.markArchived(background.id)
        XCTAssertTrue(store.unread.isEmpty, "An archived chat leaves nothing unread behind.")
    }

    func testImportedProjectIconAndLegacyDesktopOverrideSurviveRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Lab", "icon": "flask", "color": "green"]))
        try JSONEncoder().encode(["glyph.lab": "graduationcap"]).write(to: directory.appendingPathComponent("preferences.json"))
        let prefs = DesktopPreferences(directory: directory)
        XCTAssertEqual(prefs.projectIcon(project), "graduation-cap")
        prefs.clearLegacyGlyph(project.id)
        XCTAssertEqual(DesktopPreferences(directory: directory).projectIcon(project), "flask")
        let older = try XCTUnwrap(DesktopProject(["id": "old", "name": "Old project"]))
        XCTAssertEqual(prefs.projectIcon(older), "folder")
    }

    func testPartialUsageEventsKeepOtherWindowsAndPlansForTheirOwnHarness() {
        let store = DesktopStore()
        func update(_ harness: Harness, _ fields: JSONObject) {
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": fields]], from: harness)
        }
        update(.codex, ["limitId": "codex", "primary": ["usedPercent": 10, "windowDurationMins": 300],
                        "secondary": ["usedPercent": 62, "windowDurationMins": 10080, "resetsAt": 12345],
                        "planType": "pro", "credits": ["hasCredits": true, "balance": "100"]])
        update(.codex, ["limitId": "codex", "primary": ["usedPercent": 50, "windowDurationMins": 300]])
        update(.codex, ["limitId": "model-specific", "primary": ["usedPercent": 99]])
        update(.claude, ["limitId": "claude-code", "secondary": ["usedPercent": 30, "windowDurationMins": 10080]])
        XCTAssertEqual(store.usage[.codex]?.primary?.remaining, 50)
        XCTAssertEqual(store.usage[.codex]?.remaining, 38)
        XCTAssertEqual(store.usage[.codex]?.secondary?.reset, Date(timeIntervalSince1970: 12345))
        XCTAssertEqual(store.usage[.codex]?.plan, "pro")
        XCTAssertEqual(store.usage[.codex]?.credits, "100")
        XCTAssertEqual(store.usage[.claude]?.remaining, 70)
        XCTAssertNil(store.usage[.claude]?.primary)
        let snapshot = AccountUsage.snapshot(["secondary": ["usedPercent": 35], "planType": "team"],
                                             before: nil, current: store.usage[.claude])
        XCTAssertEqual(snapshot?.secondary?.remaining, 70)
        XCTAssertEqual(snapshot?.plan, "team")
    }

    func testClaudeModelLimitsSitBesideTheMainMeterWithoutMovingIt() {
        let store = DesktopStore()
        func update(_ harness: Harness, _ fields: JSONObject) {
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": fields]], from: harness)
        }
        let weekly = { (used: Int) -> JSONObject in ["usedPercent": used, "windowDurationMins": 10080] }
        update(.claude, ["limitId": "claude-code", "limitName": "Claude Code", "secondary": weekly(33)])
        update(.claude, ["limitId": "claude-code-fable", "limitName": "Fable", "secondary": weekly(40)])
        update(.claude, ["limitId": "claude-code", "secondary": weekly(34)])
        update(.claude, ["limitId": "claude-code-fable", "limitName": "Fable", "secondary": weekly(41)])
        update(.codex, ["limitId": "codex", "primary": ["usedPercent": 10, "windowDurationMins": 300]])
        update(.codex, ["limitId": "codex_bengalfox", "limitName": "GPT-5.3-Codex-Spark", "primary": weekly(99)])
        let claude = store.usage[.claude]
        XCTAssertEqual(claude?.remaining, 66, "The sidebar meter tracks overall usage only.")
        XCTAssertEqual(claude?.models.map(\.id), ["claude-code-fable"])
        let fable = claude?.models.first
        XCTAssertEqual(fable?.secondary?.remaining, 59)
        XCTAssertEqual(fable.flatMap { limit in limit.secondary.map(limit.title) }, "Fable weekly limit")
        XCTAssertEqual(store.usage[.codex]?.remaining, 90)
        XCTAssertEqual(store.usage[.codex]?.models, [], "Codex's model-specific quotas aren't shown.")

        // A read lists every bucket by ID. The main bucket isn't a model limit, and models sort by name.
        let buckets: [String: JSONObject] = [
            "claude-code": ["limitId": "claude-code", "limitName": "Claude Code", "secondary": weekly(35)],
            "claude-code-opus": ["limitId": "claude-code-opus", "limitName": "Opus", "primary": ["usedPercent": 5]],
            "claude-code-fable": ["limitId": "claude-code-fable", "limitName": "Fable", "secondary": weekly(42)],
            "claude-code-empty": ["limitId": "claude-code-empty", "limitName": "Empty"],
        ]
        let read = AccountUsage.models(in: buckets, besides: Harness.claude.limitID)
        XCTAssertEqual(read.map(\.name), ["Fable", "Opus"])
        XCTAssertEqual(read.last.flatMap { limit in limit.primary.map(limit.title) }, "Opus limit")
        let overall = buckets["claude-code"]
        XCTAssertEqual(AccountUsage.snapshot(overall, models: read, before: claude, current: claude)?.models, read)
        // An overall update that lands during a first read doesn't discard the read's model limits.
        let streamed = AccountUsage(["secondary": weekly(36)])
        XCTAssertEqual(AccountUsage.snapshot(overall, models: read, before: nil, current: streamed)?.models, read)
        // Model limits that land during a read are newer than the read's.
        XCTAssertEqual(AccountUsage.snapshot(overall, models: read, before: nil, current: claude)?.models, claude?.models)
    }

    func testAntigravityMeterShowsOnlyTheGeminiLimits() {
        let store = DesktopStore()
        func update(_ fields: JSONObject) {
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": fields]], from: .antigravity)
        }
        let window = { (used: Int, minutes: Int) -> JSONObject in ["usedPercent": used, "windowDurationMins": minutes] }
        update(["limitId": "antigravity", "limitName": "Antigravity", "primary": window(12, 300), "secondary": window(38, 10080)])
        // Azel runs only the Gemini models, so another group's limits, as an older desktop server sent them, stay off.
        update(["limitId": "antigravity-claude-and-gpt", "limitName": "Claude and GPT",
                "primary": window(0, 300), "secondary": window(80, 10080)])
        update(["limitId": "antigravity", "primary": window(15, 300)])
        let usage = store.usage[.antigravity]
        XCTAssertEqual(usage?.remaining, 62)
        XCTAssertEqual(usage?.primary?.label(default: ""), "5-hour limit")
        XCTAssertEqual(usage?.secondary?.label(default: ""), "Weekly limit")
        XCTAssertEqual(usage?.models, [])
    }

    func testAntigravityUsagePanelShowsTheGeminiLimits() async throws {
        _ = NSApplication.shared
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = DesktopStore()
        let now = Date().timeIntervalSince1970
        let window = { (used: Int, minutes: Int, hours: Double?) -> JSONObject in
            var fields: JSONObject = ["usedPercent": used, "windowDurationMins": minutes]
            fields["resetsAt"] = hours.map { now + $0 * 3_600 }
            return fields
        }
        let fields: JSONObject = ["limitId": "antigravity", "limitName": "Antigravity",
                                  "primary": window(12, 300, 3), "secondary": window(38, 10080, 147)]
        store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": fields]], from: .antigravity)
        let size = CGSize(width: 420, height: 300)
        let root = VStack(alignment: .leading, spacing: 0) {
            SidebarUsageMeters()
            Spacer(minLength: 0)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(store).environment(prefs).environment(DesktopNavigation())
            .environment(\.desktopMotion, nil)
        let host = NSHostingView(rootView: root)
        let testWindow = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        testWindow.contentView = host
        testWindow.alphaValue = 0
        testWindow.orderBack(nil)
        defer { testWindow.orderOut(nil) }
        try await settle(host, in: testWindow)
        // The Antigravity meter sits under the Codex and Claude Code ones.
        try click(CGPoint(x: 16, y: size.height - 88), in: testWindow)
        try await settle(host, in: testWindow)
        try snapshot(host, name: "sidebar-usage-antigravity")
        XCTAssertEqual(store.usage[.antigravity]?.remaining, 62)
    }

    func testClaudeUsagePanelListsModelLimitsUnderTheOverallLimits() async throws {
        _ = NSApplication.shared
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = DesktopStore()
        let now = Date().timeIntervalSince1970
        let window = { (used: Int, minutes: Int, hours: Double) -> JSONObject in
            ["usedPercent": used, "windowDurationMins": minutes, "resetsAt": now + hours * 3_600]
        }
        for fields: JSONObject in [
            ["limitId": "claude-code", "limitName": "Claude Code", "primary": window(12, 300, 3), "secondary": window(33, 10080, 54)],
            ["limitId": "claude-code-fable", "limitName": "Fable", "secondary": window(40, 10080, 54)],
        ] {
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": fields]], from: .claude)
        }
        let size = CGSize(width: 420, height: 260)
        let root = VStack(alignment: .leading, spacing: 0) {
            SidebarUsageMeters()
            Spacer(minLength: 0)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(store).environment(prefs).environment(DesktopNavigation())
            .environment(\.desktopMotion, nil)
        let host = NSHostingView(rootView: root)
        let testWindow = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        testWindow.contentView = host
        testWindow.alphaValue = 0
        testWindow.orderBack(nil)
        defer { testWindow.orderOut(nil) }
        try await settle(host, in: testWindow)
        // The Claude Code meter sits under the Codex one.
        try click(CGPoint(x: 16, y: size.height - 52), in: testWindow)
        try await settle(host, in: testWindow)
        try snapshot(host, name: "sidebar-usage-claude-models")
        XCTAssertEqual(store.usage[.claude]?.remaining, 67)
    }

    func testManualOrderingSectionsAndPriorityPersistWithoutDroppingChats() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefs = DesktopPreferences(directory: directory)
        let first = try XCTUnwrap(DesktopSession(["id": "one"], harness: .codex))
        let second = try XCTUnwrap(DesktopSession(["id": "two"], harness: .claude))
        let third = try XCTUnwrap(DesktopSession(["id": "three"], harness: .codex))
        let original = [first, second, third]
        prefs.sidebarOptions.sections = ["Coursework"]
        prefs.sidebarOptions.assignment["p"] = "Coursework"
        prefs.sidebarOptions.priority = true
        prefs.sidebarOptions.move(first.id, relativeTo: third.id, placement: .after, among: original)
        let saved = DesktopPreferences(directory: directory).sidebarOptions
        XCTAssertEqual(saved, prefs.sidebarOptions)
        XCTAssertEqual(saved.ordered(original).map(\.id), [second.id, third.id, first.id])
        prefs.sidebarOptions.move(first.id, relativeTo: second.id, placement: .before, among: original)
        XCTAssertEqual(prefs.sidebarOptions.ordered(original).map(\.id), original.map(\.id))
    }

    func testFileAndTextResultsStayInWorkspaceAndOpenTheMatchingLine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Research.md")
        try "Title\nA line\nA needle appears here.\n".write(to: file, atomically: true, encoding: .utf8)
        try "needle".write(to: directory.appendingPathComponent(".git/skip.md"), atomically: true, encoding: .utf8)
        try "needle".write(to: directory.appendingPathComponent("ignored.key"), atomically: true, encoding: .utf8)
        let byName = await WorkspaceFileSearch.find("research", roots: [directory.path], text: false)
        XCTAssertEqual(byName.map(\.url), [file.resolvingSymlinksInPath()])
        XCTAssertEqual(byName.first?.context, "Research.md")
        let byText = await WorkspaceFileSearch.find("NEEDLE", roots: [directory.path, directory.path], text: true)
        XCTAssertEqual(byText.map(\.url), [file.resolvingSymlinksInPath()])
        XCTAssertEqual(byText.first?.line, 3)
        XCTAssertEqual(byText.first?.context, "A needle appears here.")
    }

    func testProjectRowWhitespaceTogglesAndActionsRemainUsableAfterDismissal() async throws {
        _ = NSApplication.shared
        let store = DesktopStore()
        let project = try XCTUnwrap(DesktopProject(["id": "p", "name": "Lab", "icon": "flask"]))
        var chat = try XCTUnwrap(DesktopSession(["id": "chat", "name": "Notes"], harness: .codex))
        chat.projectID = project.id
        store.projects = [project]
        store.sessions = [chat]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prefs = DesktopPreferences(directory: directory)
        let nav = DesktopNavigation()
        let size = CGSize(width: 600, height: 480)
        var rowHeight: CGFloat = 0
        let root = VStack(alignment: .leading, spacing: 0) {
            ProjectRow(project: project, sessions: [chat], hoveredProject: .constant(project.id), drag: ProjectDrag()).frame(width: 240)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
            Spacer(minLength: 0)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(store).environment(prefs).environment(nav)
            .environment(\.desktopMotion, nil)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.acceptsMouseMovedEvents = true
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle(host, in: window)
        let unusedSpace = CGPoint(x: 162, y: size.height - 15)
        let collapsedHeight = rowHeight
        XCTAssertGreaterThan(collapsedHeight, 0)
        nav.newChat(project, store: store, prefs: prefs)
        try await settle(host, in: window)
        XCTAssertEqual(rowHeight, collapsedHeight)
        try click(unusedSpace, in: window)
        try await settle(host, in: window)
        XCTAssertGreaterThan(rowHeight, collapsedHeight)
        try click(unusedSpace, in: window)
        try await settle(host, in: window)
        XCTAssertEqual(rowHeight, collapsedHeight)

        // The first item in the project menu pins or unpins. Reopen it after
        // each dismissal to catch invalidated anchors or lost action targets.
        for pinned in [true, false] {
            let at = CGPoint(x: 205, y: size.height - 15)
            try click(at, in: window)
            try await settle(host, in: window)
            try click(CGPoint(x: 290, y: size.height - 52), in: window)
            try await settle(host, in: window)
            XCTAssertEqual(prefs.isPinned(project.id), pinned)
        }
    }

    func testNewProjectFolderOpensBothAppearancePickers() async throws {
        _ = NSApplication.shared
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let size = CGSize(width: 650, height: 550)
        let root = ZStack {
            PanelColor.canvas
            ProjectEditor(project: nil).panelSurface()
        }.frame(width: size.width, height: size.height).popupHost()
            .environment(DesktopStore()).environment(prefs).environment(DesktopNavigation())
            .environment(\.desktopMotion, nil).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.acceptsMouseMovedEvents = true
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle(host, in: window)
        func nameField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Project name" { return field }
            return view.subviews.lazy.compactMap { nameField(in: $0) }.first
        }
        let field = try XCTUnwrap(nameField(in: host))
        let bounds = field.convert(field.bounds, to: nil)
        let folder = CGPoint(x: bounds.minX - 31, y: bounds.midY)
        try click(folder, in: window)
        try await settle(host, in: window)
        func greenPreviewPixels() throws -> Set<Int> {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            let left = Int((folder.x - 10) * scale)
            let top = Int((size.height - folder.y - 10) * scale)
            let width = Int(20 * scale)
            var pixels: Set<Int> = []
            for y in 0..<width {
                for x in 0..<width {
                    if let color = bitmap.colorAt(x: left + x, y: top + y)?.usingColorSpace(.sRGB),
                       color.greenComponent - max(color.redComponent, color.blueComponent) > 0.05 {
                        pixels.insert(y * width + x)
                    }
                }
            }
            return pixels
        }
        try snapshot(host, name: "project-appearance")
        // The first swatch row includes green. The last icon row includes a heart.
        try click(CGPoint(x: folder.x + 158, y: folder.y - 109), in: window)
        try await settle(host, in: window)
        let greenFolder = try greenPreviewPixels()
        XCTAssertGreaterThan(greenFolder.count, 12)
        try click(CGPoint(x: folder.x + 158, y: folder.y - 235), in: window)
        try await settle(host, in: window)
        let greenHeart = try greenPreviewPixels()
        XCTAssertGreaterThan(greenHeart.count, 12)
        XCTAssertGreaterThan(greenFolder.symmetricDifference(greenHeart).count, 12)
    }

    func testClickingRestingChatActionsAreaOpensChatAndMeterLinkOpensUsage() async throws {
        _ = NSApplication.shared
        let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let store = DesktopStore()
        let chat = try XCTUnwrap(DesktopSession(["id": "chat", "name": "Notes"], harness: .codex))
        store.catalog[.codex] = []
        store.threadStates[chat.id] = ThreadViewState()
        store.threadStates[chat.id]?.resumed = true
        let nav = DesktopNavigation()
        let size = CGSize(width: 500, height: 330)
        let root = VStack(alignment: .leading, spacing: 0) {
            ChatRow(session: chat).frame(width: 240)
            SidebarUsageMeters()
            Spacer(minLength: 0)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
            .popupHost().environment(store).environment(prefs).environment(nav)
            .environment(\.desktopMotion, nil)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle(host, in: window)
        try click(CGPoint(x: 228, y: size.height - 14), in: window)
        try await settle(host, in: window)
        XCTAssertEqual(store.selected?.id, chat.id)
        try click(CGPoint(x: 15, y: size.height - 44), in: window)
        try await settle(host, in: window)
        try snapshot(host, name: "sidebar-usage-panel")
        try click(CGPoint(x: 103, y: size.height - 126), in: window)
        try await settle(host, in: window)
        XCTAssertEqual(nav.settings, .usage)
    }

    func testSearchOpensTextHitAtItsLineInsideTheInspector() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Notes.md")
        try """
        Notes
        Search needle appears here.
        """.write(to: file, atomically: true, encoding: .utf8)
        let prefs = DesktopPreferences(directory: directory)
        let store = DesktopStore()
        store.cwd = directory.path
        let nav = DesktopNavigation()
        nav.sheet = .search
        let size = CGSize(width: 720, height: 452)
        let root = ChatSearch(initial: .text).frame(width: size.width, height: size.height).popupHost()
            .environment(store).environment(prefs).environment(nav)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -12000, y: 0), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle(host, in: window)
        func searchField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Search text" { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let field = try XCTUnwrap(searchField(in: host))
        field.stringValue = "needle"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await Task.sleep(for: .milliseconds(280))
        try await settle(host, in: window)
        try snapshot(host, name: "project-text-search")
        try click(CGPoint(x: 95, y: size.height - 81), in: window)
        try await settle(host, in: window)
        guard case .file(let opened) = nav.inspector.pages.selection else { return XCTFail("Search should open the file in the inspector") }
        XCTAssertEqual(opened.url, file.resolvingSymlinksInPath())
        XCTAssertEqual(opened.line, 2)
        XCTAssertNil(nav.sheet)
    }

    func testHistoryReturnsToUnsentDraftAndProjectWithoutDeletingForwardEdits() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prefs = DesktopPreferences(directory: directory)
        let store = DesktopStore()
        store.catalog[.codex] = []
        let chat = try XCTUnwrap(DesktopSession(["id": "old"], harness: .codex))
        store.threadStates[chat.id] = ThreadViewState()
        store.threadStates[chat.id]?.resumed = true
        let project = try XCTUnwrap(DesktopProject(["id": "p", "name": "Project", "roots": ["/example"]]))
        store.projects = [project]
        let nav = DesktopNavigation()
        nav.newChat(project, store: store, prefs: prefs)
        store.draft = "Unsent notes"
        store.planMode = true
        nav.visit(chat, store: store)
        nav.navigateHistory(-1, store: store)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.cwd, "/example")
        XCTAssertEqual(store.currentProject?.id, project.id)
        XCTAssertEqual(store.draft, "Unsent notes")
        XCTAssertTrue(store.planMode)
        store.draft += " revised"
        nav.navigateHistory(1, store: store)
        XCTAssertEqual(store.selected?.id, chat.id)
        nav.navigateHistory(-1, store: store)
        XCTAssertEqual(store.draft, "Unsent notes revised")
        nav.newChat(nil, store: store, prefs: prefs)
        XCTAssertEqual(nav.historyIndex, nav.history.count - 1)
    }

    func testArchivedChatStaysOutOfHistoryAndStaleListUntilRestored() throws {
        let store = DesktopStore()
        let nav = DesktopNavigation()
        store.catalog[.codex] = []
        let chats = try ["first", "archived", "last"].map { id in
            let chat = try XCTUnwrap(DesktopSession(["id": id], harness: .codex))
            let state = ThreadViewState()
            state.resumed = true
            store.threadStates[chat.id] = state
            nav.visit(chat, store: store)
            return chat
        }
        let started = store.archiveRevision
        let removed = chats[1]
        store.receive(["method": "thread/archived", "params": ["threadId": removed.threadID]], from: .codex)
        store.mergeListedSessions(chats, requestedAt: started)
        nav.visit(removed, store: store)
        XCTAssertEqual(store.selected?.id, chats[2].id)
        nav.navigateHistory(-1, store: store)
        XCTAssertEqual(store.selected?.id, chats[0].id)
        XCTAssertNil(store.sessionIndex[removed.id])
        store.mergeListedSessions(chats, requestedAt: store.archiveRevision)
        nav.navigateHistory(1, store: store)
        XCTAssertEqual(store.selected?.id, removed.id)
    }

    private func snapshot(_ host: NSView, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name + ".png"))
    }

    private func settle(_ host: NSView, in window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    private func click(_ point: CGPoint, in window: NSWindow) throws {
        try clickTestWindow(window, at: point)
    }
}

extension SidebarTests {
    func testPriorityGroupsUseLocalDatesAndKeepManualOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 8)))
        let start = calendar.startOfDay(for: now)
        func chat(_ id: String, hoursAgo: Int) throws -> DesktopSession {
            let time = start.addingTimeInterval(TimeInterval(-3600 * hoursAgo))
            return try XCTUnwrap(DesktopSession(["id": id, "updatedAt": time.timeIntervalSince1970], harness: .codex))
        }
        var active = try chat("active", hoursAgo: 50)
        active.active = true
        let pinned = try chat("pinned", hoursAgo: 1)
        let midnight = try chat("midnight", hoursAgo: 0)
        let yesterday = try chat("yesterday", hoursAgo: 23)
        let earlier = try chat("earlier", hoursAgo: 24)
        var options = SidebarOptions()
        options.sort = .manual
        options.manualOrder = [active.id, active.id, pinned.id]
        let list = options.ordered([pinned, midnight, earlier, active, yesterday])
        let groups = PriorityChats(list, now: now, calendar: calendar, pinned: { $0 == pinned.id })
        XCTAssertEqual(groups.priority, [active, pinned])
        XCTAssertEqual(groups.today, [midnight])
        XCTAssertEqual(groups.yesterday, [yesterday])
        XCTAssertEqual(groups.earlier, [earlier])
        XCTAssertEqual(groups.largestSection, 2)
    }
}

extension FilePreviewTests {
    func testPrioritySidebarRevealsOlderChats() async throws {
        let store = DesktopStore()
        let prefs = DesktopPreferences(directory: try directory())
        prefs.sidebarOptions.priority = true
        store.sessions = try (1...21).map { index in
            let title = index == 21 ? "Winter planning" : "Research notes \(index)"
            return try XCTUnwrap(DesktopSession(["id": "\(index)", "name": title], harness: .codex))
        }
        let sidebar = ProjectSidebar().environment(store).environment(prefs).environment(DesktopNavigation())
        let window = window(sidebar, size: CGSize(width: 270, height: 1_160))
        defer { window.orderOut(nil) }
        let button = try await renderedCenter("Show more", in: window)
        XCTAssertTrue(try visibleText(in: window, matching: "Winter planning").isEmpty)
        try click(button, in: window)
        _ = try await renderedCenter("Winter planning", in: window, snapshot: "priority-sidebar")
        XCTAssertTrue(try visibleText(in: window, matching: "Show more").isEmpty)
    }
}

extension SidebarTests {
    func testIndividualSidebarUpdatesMatchFullResortAndKeepTheSelectedProject() throws {
        let store = DesktopStore()
        let project = try XCTUnwrap(DesktopProject(["id": "lab", "name": "Lab",
                                                    "members": [["harness": "codex", "threadId": "0"]]]))
        store.projects = [project]
        for index in 0..<80 {
            let chat = try XCTUnwrap(DesktopSession(["id": "\(index)", "updatedAt": index % 8], harness: .codex))
            store.sessionIndex[chat.id] = chat
        }
        store.selected = store.sessionIndex["codex/0"]
        store.rebuildSessions()
        for index in 0..<180 {
            let id = "codex/\(index * 23 % 80)"
            store.sessionIndex[id]?.title = "Updated \(index)"
            store.sessionIndex[id]?.active.toggle()
            store.sessionIndex[id]?.updatedAt = Date(timeIntervalSince1970: TimeInterval(index % 13))
            store.updateListedSession(id)
            let expected = store.sessionIndex.values.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
            XCTAssertEqual(store.sessions, expected)
            XCTAssertEqual(store.selected, store.sessionIndex["codex/0"])
            XCTAssertEqual(store.selected?.projectID, project.id)
        }
    }
}
