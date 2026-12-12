import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

/// Run each method in a fresh release test process for first-use timings.
/// Uses in-memory sessions so network and provider availability cannot mask layout costs.
@MainActor
final class StartupPerformanceTests: XCTestCase {
    func testNewChatStartup() throws { try openWorkspace(priority: false) }
    func testPriorityStartup() throws { try openWorkspace(priority: true) }

    private func openWorkspace(priority: Bool) throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = ContinuousClock.now
        func elapsed() -> Double {
            let duration = ContinuousClock.now - start
            return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }

        _ = NSApplication.shared
        let store = DesktopStore()
        store.started = true
        store.pendingLists = Set(Harness.allCases.map(DesktopStore.SidebarList.chats)).union([.projects])
        let prefs = DesktopPreferences(directory: directory)
        if priority { prefs.sidebarOptions.priority = true }
        let root = WorkspaceView().environment(store).environment(prefs)
            .environment(DesktopNavigation()).themeHost(prefs)
        let ready = elapsed()
        let frame = CGRect(x: -12_000, y: 0, width: 1180, height: 775)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func flush() {
            RunLoop.current.run(until: Date())
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        flush()
        let presented = elapsed()
        let now = Int(Date().timeIntervalSince1970)
        for index in 0..<150 {
            let session = try XCTUnwrap(DesktopSession(["id": "chat-\(index)", "name": "Chat number \(index) about a topic",
                                                      "cwd": "/tmp", "updatedAt": now - index * 1800],
                                                     harness: index.isMultiple(of: 3) ? .claude : .codex))
            store.sessionIndex[session.id] = session
        }
        store.catalogFailures = Set(Harness.allCases)
        store.rebuildSessions()
        store.pendingLists = []
        flush()
        let loaded = elapsed()
        print(String(format: "PERF ready %.2f first workspace %.2f loaded %.2f ms", ready, presented, loaded))

        let startUpdates = elapsed()
        for index in 0..<30 {
            let id = store.sessions[index].id
            store.sessionIndex[id]?.updatedAt = Date(timeIntervalSince1970: Double(now + index))
            store.rebuildSessions()
            flush()
        }
        print(String(format: "PERF sidebar reorder %.2f ms", (elapsed() - startUpdates) / 30))
        XCTAssertEqual(store.sessions.count, 150)
    }
}

extension StartupPerformanceTests {
    func testBackgroundSidebarActivity() throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        for count in [150, 4_000] {
            let store = DesktopStore()
            for index in 0..<count {
                let session = try XCTUnwrap(DesktopSession(["id": "chat-\(index)", "updatedAt": index / 3],
                                                         harness: .codex))
                store.sessionIndex[session.id] = session
            }
            store.rebuildSessions()
            let start = ContinuousClock.now
            for index in 0..<50 {
                let id = "chat-\(index * 997 % count)"
                let params: JSONObject = ["threadId": id, "turn": ["id": "turn-\(index)"]]
                store.receive(["method": "turn/started", "params": params], from: .codex)
                store.receive(["method": "turn/completed", "params": params], from: .codex)
            }
            let elapsed = (ContinuousClock.now - start).components
            let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            print(String(format: "PERF %d sidebar entries %.3f ms per event", count, ms / 100))
            XCTAssertEqual(store.sessions.count, count)
            XCTAssertFalse(store.sessions.contains { $0.active })
        }
    }
}
