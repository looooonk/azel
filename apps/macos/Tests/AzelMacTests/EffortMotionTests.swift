import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testEffortLabelAndSliderCycleTogetherAndRespectReduceMotion() async throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "The system disables this animation")
        let prefs = DesktopPreferences(directory: try directory())
        let test = VStack(spacing: 16) {
            Text("Persistent").font(DesktopFont.font(size: 14, weight: .semibold))
                .modifier(EffortColor(effort: "persistent"))
            Capsule().modifier(EffortColor(effort: "ultra")).frame(width: 220, height: 26)
        }
        .padding(12)
        .environment(prefs)
        let window = window(test, size: CGSize(width: 244, height: 105), backingScale: 2)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        func sweeps() -> [CAGradientLayer] {
            descendants(of: host).flatMap { $0.layer?.sublayers ?? [] }
                .compactMap { $0 as? CAGradientLayer }.filter { $0.animation(forKey: "effort") != nil }
        }
        try await settle(window, 0.3)
        let layers = sweeps()
        XCTAssertEqual(layers.count, 2)
        for layer in layers {
            let animation = try XCTUnwrap(layer.animation(forKey: "effort") as? CAKeyframeAnimation)
            XCTAssertEqual(animation.duration, 4)
            XCTAssertEqual(animation.values?.count, 25)
            XCTAssertEqual(layer.colors?.count, 9)
            XCTAssertGreaterThan(layer.bounds.width, 10)
        }
        func leadingColor(_ layer: CAGradientLayer) throws -> NSColor {
            let colors = try XCTUnwrap(layer.presentation()?.colors as? [CGColor])
            return try XCTUnwrap(colors.first.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
        }
        var seen: [NSColor] = []
        for _ in 0..<8 {
            try await settle(window, 0.13)
            let colors = try layers.map(leadingColor)
            guard colors.count == 2 else { return }
            XCTAssertEqual(colors[0].redComponent, colors[1].redComponent, accuracy: 0.05)
            XCTAssertEqual(colors[0].greenComponent, colors[1].greenComponent, accuracy: 0.05)
            XCTAssertEqual(colors[0].blueComponent, colors[1].blueComponent, accuracy: 0.05)
            seen.append(colors[0])
        }
        XCTAssertGreaterThan(Set(seen).count, 4)

        prefs.reduceMotion = true
        try await settle(window)
        XCTAssertTrue(sweeps().isEmpty)
        prefs.reduceMotion = false
        try await settle(window)
        XCTAssertEqual(sweeps().count, 2)
    }

    /// Sample the test process only while the two gradients are on screen.
    func testRestingAnimatedEffortMenu() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        let prefs = DesktopPreferences(directory: try directory())
        prefs.reduceMotion = env["AZEL_PERF_REDUCE_MOTION"] == "1"
        let store = DesktopStore()
        let levels: [JSONObject] = ["low", "medium", "high", "persistent"].map { ["reasoningEffort": $0] }
        let model = try XCTUnwrap(ModelChoice(["id": "test", "displayName": "Example model", "supportedReasoningEfforts": levels]))
        store.models = [model]
        store.model = model.id
        store.effort = "persistent"
        let view = ModelPopover().environment(store).environment(prefs).padding(10)
        let window = window(view, size: CGSize(width: 268, height: 120), backingScale: 2)
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)

        func cpu() -> Double {
            var info = rusage()
            getrusage(RUSAGE_SELF, &info)
            return Double(info.ru_utime.tv_sec + info.ru_stime.tv_sec) * 1000 + Double(info.ru_utime.tv_usec + info.ru_stime.tv_usec) / 1000
        }
        let start = cpu()
        try await Task.sleep(for: .seconds(3))
        print("PERF resting effort menu CPU \(cpu() - start) ms")
    }
}
