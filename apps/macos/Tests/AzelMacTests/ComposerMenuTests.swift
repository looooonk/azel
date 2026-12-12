import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testPluginsAppearWhileGoalsArePendingAndRefreshAfterConnection() async throws {
        let runtime = #"""
        import json, sys
        pending = []
        reads = 0
        installed = 0
        def reply(identifier, response):
            print(json.dumps({"id":identifier, "result":response}), flush=True)
        for line in sys.stdin:
            request = json.loads(line)
            if 'id' not in request: continue
            method = request["method"]
            result = {}
            if method == "experimentalFeature/list":
                reads += 1
                pending.append(request["id"])
                continue
            if method == "plugin/installed":
                installed += 1
                plugin = {"id":"sample@local","name":"sample","installed":True,"enabled":True,
                          "interface":{"displayName":"Sample plugin"}}
                result = {"marketplaces":[{"plugins":[plugin]}]}
            if method == "finish":
                for item in pending: reply(item, {"data":[{"name":"goals","enabled":True}]})
                pending.clear()
                result = {"goals":reads, "installed":installed}
            reply(request["id"], result)
        """#
        let store = DesktopStore { harness in
            RuntimePeer(harness: harness, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                        arguments: ["-u", "-c", runtime])
        }
        defer { store.shutdown() }
        store.models = [try XCTUnwrap(ModelChoice(["model": "sample", "displayName": "Example model"]))]
        store.chooseModel("sample")
        let folder = try directory()
        store.cwd = folder.path
        let root = VStack { Spacer(); ComposerView().padding(16) }.frame(width: 720, height: 480)
            .popupHost().environment(store).environment(DesktopPreferences(directory: folder)).environment(DesktopNavigation())
        let window = window(root, size: CGSize(width: 720, height: 480), acceptsKeys: true)
        defer { window.orderOut(nil) }
        try await settle(window)
        let peer = try await store.connect(.codex)
        try await settle(window)
        try click(CGPoint(x: 37, y: 37), in: window)
        try await settle(window)
        let labels = try visibleText(in: window, snapshot: "plugins-pending").map(\.0)
        XCTAssertTrue(labels.contains { $0.contains("Sample plugin") }, "\(labels)")
        let first = try await peer.request("finish", [:])
        XCTAssertEqual(first["installed"] as? Int, 1)
        XCTAssertEqual(first["goals"] as? Int, 1)
        try await settle(window)
        try click(CGPoint(x: 35, y: 400), in: window)
        store.cwd = folder.appendingPathComponent("another").path
        try await settle(window)
        let next = try await peer.request("finish", [:])
        XCTAssertEqual(next["installed"] as? Int, 2)
        XCTAssertEqual(next["goals"] as? Int, 1)
    }

    func testRestoringDraftCannotDuplicateRenamedPlugin() throws {
        let store = DesktopStore()
        func plugin(_ title: String) throws -> ComposerPlugin {
            try XCTUnwrap(ComposerPlugin(["id": "test@local", "name": "test", "enabled": true, "installed": true,
                                          "interface": ["displayName": title]]))
        }
        let initial = ComposerInput(text: "Earlier", attachments: [], mentions: [try plugin("Old name")])
        store.mentions = [try plugin("New name")]
        store.restoreDraft(initial, text: "Earlier")
        XCTAssertEqual(store.mentions.map(\.id), ["test@local"])
    }
}
