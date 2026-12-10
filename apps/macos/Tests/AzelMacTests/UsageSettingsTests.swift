import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class UsageSettingsTests: XCTestCase {
    func testSidebarCountdownUsesOnlyWholeDaysAndHours() {
        let now = Date()
        for (seconds, label) in [(53 * 3_600 + 3_599, "Resets in 2d 5h"), (86_400, "Resets in 1d"),
                                 (3_600, "Resets in 1h"), (3_599, "Resets in <1h"), (0, "Reset due")] {
            XCTAssertEqual(UsageFormat.meterReset(now.addingTimeInterval(Double(seconds)), now: now), label)
        }
    }

    func testPlanNamesFollowTheHarnessAndSkipUnknownPlans() {
        XCTAssertEqual(UsageFormat.plan("pro", for: .codex), "ChatGPT Pro (More)")
        XCTAssertEqual(UsageFormat.plan("prolite", for: .codex), "ChatGPT Pro")
        XCTAssertEqual(UsageFormat.plan("PLUS", for: .codex), "ChatGPT Plus")
        XCTAssertEqual(UsageFormat.plan("edu_plus", for: .codex), "ChatGPT Edu Plus")
        XCTAssertEqual(UsageFormat.plan("future_tier", for: .codex), "ChatGPT Future Tier")
        XCTAssertEqual(UsageFormat.plan("max", for: .claude), "Claude Max")
        for missing in [nil, "", "  ", "unknown"] {
            XCTAssertNil(UsageFormat.plan(missing, for: .codex))
        }
    }

    func testResetCountdownKeepsTheTwoLargestUnits() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let later = { (seconds: TimeInterval) in now.addingTimeInterval(seconds) }
        XCTAssertEqual(UsageFormat.reset(later(4 * 86_400 + 20 * 3_600 + 33 * 60), now: now), "Resets in 4d 20h")
        XCTAssertEqual(UsageFormat.reset(later(2 * 3_600), now: now), "Resets in 2h")
        XCTAssertEqual(UsageFormat.reset(later(14 * 60 + 5), now: now), "Resets in 14m")
        XCTAssertEqual(UsageFormat.reset(later(30), now: now), "Resets in less than a minute")
        XCTAssertEqual(UsageFormat.reset(later(-600), now: now), "Resets in less than a minute")
        XCTAssertNil(UsageFormat.reset(nil, now: now))
    }

    func testCreditBalancesReadAsSentences() {
        XCTAssertEqual(UsageFormat.credits("62,500"), "62,500 credits remaining")
        XCTAssertEqual(UsageFormat.credits("1"), "1 credit remaining")
        XCTAssertEqual(UsageFormat.credits("0"), "0 credits remaining")
        XCTAssertEqual(UsageFormat.credits("Unlimited"), "Unlimited credits")
    }

    func testUsagePageSnapshotsForBothHarnessesAndAMissingHarness() throws {
        _ = NSApplication.shared
        let hour: TimeInterval = 3_600
        let now = Date().timeIntervalSince1970
        for (name, claude) in [("both", true), ("codex-only", false)] {
            let store = DesktopStore()
            // Host the page without launching either harness.
            store.started = true
            store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": [
                "limitId": "codex", "planType": "prolite",
                "primary": ["usedPercent": 29, "windowDurationMins": 300, "resetsAt": now + 2 * hour + 900] as JSONObject,
                "secondary": ["usedPercent": 46, "windowDurationMins": 10080, "resetsAt": now + 116 * hour + 300] as JSONObject,
                "credits": ["hasCredits": true, "unlimited": false, "balance": "62500"],
            ] as JSONObject]], from: .codex)
            if claude {
                store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": [
                    "limitId": "claude-code",
                    "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": now + 3 * hour + 120] as JSONObject,
                    "secondary": ["usedPercent": 71, "windowDurationMins": 10080, "resetsAt": now + 50 * hour + 120] as JSONObject,
                ] as JSONObject]], from: .claude)
                store.receive(["method": "account/rateLimits/updated", "params": ["rateLimits": [
                    "limitId": "claude-code-fable", "limitName": "Fable",
                    "secondary": ["usedPercent": 84, "windowDurationMins": 10080, "resetsAt": now + 50 * hour + 120] as JSONObject,
                ] as JSONObject]], from: .claude)
                XCTAssertEqual(store.usage[.claude]?.remaining, 29)
                XCTAssertEqual(store.usage[.claude]?.models.map(\.name), ["Fable"])
            }
            XCTAssertEqual(store.usage[.codex]?.primary?.label(default: ""), "5-hour limit")
            XCTAssertEqual(store.usage[.codex]?.secondary?.label(default: ""), "Weekly limit")
            XCTAssertEqual(UsageFormat.plan(store.usage[.codex]?.plan, for: .codex), "ChatGPT Pro")
            let prefs = DesktopPreferences(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let navigation = DesktopNavigation()
            navigation.settings = .usage
            let size = NSSize(width: 1180, height: 900)
            for dark in [true, false] {
                let host = NSHostingView(rootView: WorkspaceView().environment(store).environment(prefs)
                    .environment(navigation).environment(\.colorScheme, dark ? .dark : .light).tint(prefs.accent))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try attach(image, name: "usage-\(name)-\(dark ? "dark" : "light")")
                window.orderOut(nil)
            }
        }
    }

    private func attach(_ image: NSBitmapImageRep, name: String) throws {
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        add(attachment)
        if let out = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            let folder = URL(fileURLWithPath: out, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name + ".png"))
        }
    }
}
