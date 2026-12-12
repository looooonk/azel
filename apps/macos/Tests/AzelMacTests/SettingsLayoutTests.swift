import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testSettingsFitBesideAWideSidebar() async throws {
        let prefs = DesktopPreferences(directory: try directory())
        prefs.sendKey = "Command–Return"
        let store = DesktopStore()
        let model = try XCTUnwrap(ModelChoice(["model": "example", "displayName": "GPT-6.3 Astra (Persistent)"]))
        for harness in Harness.allCases {
            store.catalog[harness] = [model]
            store.usage[harness] = AccountUsage(["planType": "pro", "primary": ["usedPercent": 42, "windowDurationMins": 300,
                                                    "resetsAt": Date().timeIntervalSince1970 + 7_200] as JSONObject])
        }
        let nav = DesktopNavigation()
        for page in SettingsPage.allCases where page != .statistics {
            nav.settings = page
            let view = SettingsDetail(page: page).environment(prefs).environment(store).environment(nav)
                .font(DesktopFont.font(size: 13))
            let window = window(view, size: CGSize(width: 339, height: 740))
            defer { window.orderOut(nil) }
            try await settle(window)
            let labels = try visibleText(in: window, snapshot: "settings-compact-" + page.rawValue).map(\.0)
            XCTAssertTrue(labels.contains { $0.contains(page.rawValue) }, "\(labels)")
            if page == .general {
                XCTAssertTrue(labels.contains { $0.contains("Command") && $0.contains("Return") }, "\(labels)")
            } else if page == .configuration {
                XCTAssertTrue(labels.contains { $0.contains("Persistent") }, "\(labels)")
            } else if page == .usage {
                XCTAssertFalse(labels.contains { $0.contains("Claude Pro (More)") || $0.contains("Google Pro (More)") })
            }
        }
    }

    func testCompactStatistics() async throws {
        let history = StatisticsHistory()
        let today = Calendar.current.startOfDay(for: .now)
        for (index, harness) in Harness.allCases.enumerated() {
            let model = ["gpt-6.3-astra","claude-opus-5-5","gemini-4-neon-xhigh"][index]
            history.records.append(DailyTokens(day: today, harness: harness, model: model, tokens: Int64(index + 1) * 123_456_789))
        }
        let view = StatisticsReport(history: history)
            .font(DesktopFont.font(size: 13)).padding(.horizontal, 30).padding(.vertical, 20)
        let window = window(view, size: CGSize(width: 339, height: 800))
        defer { window.orderOut(nil) }
        try await settle(window)
        let report = try visibleText(in: window, snapshot: "settings-compact-Statistics")
        XCTAssertTrue(report.contains { $0.0.contains("Antigravity") }, "\(report)")
    }
}
