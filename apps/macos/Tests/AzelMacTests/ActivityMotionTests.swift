import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testActiveLabelHasNoGlintWithMotionDisabled() async throws {
        let label = ActiveTranscriptLabel(title: "Working").padding(10)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, nil)
        let window = window(label, size: CGSize(width: 160, height: 40))
        defer { window.orderOut(nil) }
        try await settle(window)
        let content = try XCTUnwrap(window.contentView)
        XCTAssertTrue(descendants(of: content).contains { $0 is LayerMotionView })
        XCTAssertTrue(glintBands(in: content).isEmpty)
    }

    func testActiveLabelGlintShowsOnlyThroughTheLabel() async throws {
        // At 1x, AppKit puts each of the label's views on whole points by itself, so a label that starts between
        // pixels tests whether the glint over the mark stays in the mark's own pixels.
        for (scale, top) in [(2, 10), (2, 10.25), (1, 10), (1, 10.25), (1, 10.5), (1, 10.75)] as [(CGFloat, CGFloat)] {
            let label = ActiveTranscriptLabel(title: "Working").padding(.leading, 10).padding(.top, top)
                .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .default)
            let window = window(label, size: CGSize(width: 160, height: 40), backingScale: scale)
            defer { window.orderOut(nil) }
            try await settle(window, 0.3)
            let bands = glintBands(in: try XCTUnwrap(window.contentView))
            let layers = descendants(of: try XCTUnwrap(window.contentView)).compactMap { view -> String? in
                guard view is LayerMotionView else { return nil }
                let masks = view.layer?.mask?.sublayers?.count ?? 0
                return "\(type(of: view)) \(view.frame) with \(masks) mask layers"
            }
            XCTAssertEqual(bands.count, 2, "Expected a label and a mark glint in \(layers). Reduce motion is \(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
            for (band, _) in bands { band.removeAllAnimations() }
            func image(glintAt x: CGFloat) async throws -> NSBitmapImageRep {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for (band, leading) in bands { band.position.x = leading + x }
                CATransaction.commit()
                try await settle(window, 0.05)
                return try bitmap(in: window)
            }
            func brightness(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
                return max(color.redComponent, color.greenComponent, color.blueComponent)
            }
            let bare = try await image(glintAt: -1_000)
            XCTAssertEqual(bare.pixelsWide, Int(160 * scale))
            let background = brightness(bare, 0, 0)
            // Over the orbit mark, past its edge, then over the text. A flipped or misplaced mask lights the panel
            // around them.
            for x in [7.5, 17, 40] {
                let lit = try await image(glintAt: x)
                var shown = 0, stray: [CGPoint] = []
                for y in 0..<bare.pixelsHigh {
                    for column in 0..<bare.pixelsWide where brightness(lit, column, y) - brightness(bare, column, y) > 0.03 {
                        shown += 1
                        if abs(brightness(bare, column, y) - background) < 0.01 { stray.append(CGPoint(x: column, y: y)) }
                    }
                }
                XCTAssertGreaterThan(shown, 10, "At \(scale)x from \(top), the glint at \(x) lit nothing")
                XCTAssertTrue(stray.isEmpty, "At \(scale)x from \(top), the glint at \(x) lit the panel at \(stray.prefix(8))")
            }
        }
    }

    func testActiveLabelGlintSweepsTheWholeLabelAfterItsTitleChanges() async throws {
        let title = ActivityTitle()
        let label = ActivityTitleLabel(title: title).padding(10)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .default)
        let window = window(label, size: CGSize(width: 400, height: 40))
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let content = try XCTUnwrap(window.contentView)
        // The label's width, and how far each glint travels across the label before it rests.
        func sweeps() throws -> (width: CGFloat, ends: [CGFloat]) {
            let view = try XCTUnwrap(descendants(of: content).first {
                ($0 as? LayerMotionView)?.layer?.mask?.sublayers?.first is CAGradientLayer
            })
            let ends = try glintBands(in: content).map { band, leading in
                let animation = try XCTUnwrap(band.animation(forKey: "sweep") as? CAKeyframeAnimation)
                XCTAssertEqual(animation.preferredFrameRateRange.preferred, 120)
                return try XCTUnwrap(animation.values?.last as? CGFloat) - band.bounds.width / 2 - leading
            }
            return (view.bounds.width, ends)
        }
        let short = try sweeps()
        XCTAssertEqual(short.ends.count, 2)
        for end in short.ends { XCTAssertEqual(end, short.width, accuracy: 0.5) }
        title.value = "Working through a much longer description"
        try await settle(window, 0.3)
        let long = try sweeps()
        XCTAssertGreaterThan(long.width, short.width + 100)
        XCTAssertEqual(long.ends.count, 2)
        for end in long.ends { XCTAssertEqual(end, long.width, accuracy: 0.5, "A glint stops short of the longer title") }
    }

    /// Each glint band under `view`, with the label's leading edge in the band's coordinates.
    private func glintBands(in view: NSView) -> [(band: CALayer, leading: CGFloat)] {
        func layers(_ layer: CALayer) -> [CALayer] {
            [layer] + (layer.sublayers ?? []).flatMap(layers) + (layer.mask.map(layers) ?? [])
        }
        return (view.layer.map(layers) ?? []).compactMap { layer in
            guard let sweep = layer.animation(forKey: "sweep") as? CAKeyframeAnimation,
                  let start = sweep.values?.first as? CGFloat else { return nil }
            return (layer, start + layer.bounds.width / 2)
        }
    }

    func testRunningAnimationsLeaveTheAppIdleBetweenFrames() async throws {
        let view = VStack {
            ActiveTranscriptLabel(title: "Working")
            OrbitLogo()
            CodeSkeleton(lines: 4)
        }
        .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .default)
        let window = window(view, size: CGSize(width: 240, height: 220))
        defer { window.orderOut(nil) }
        try await settle(window, 0.5)
        func cpu() -> TimeInterval {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + TimeInterval($1.tv_sec) + TimeInterval($1.tv_usec) / 1e6 }
        }
        let start = cpu()
        try await Task.sleep(for: .seconds(1))
        // Core Animation moves them in the render server. Drawn by SwiftUI, each kept a core busy.
        XCTAssertLessThan(cpu() - start, 0.25)
    }
}

@Observable private final class ActivityTitle {
    var value = "Working"
}

private struct ActivityTitleLabel: View {
    let title: ActivityTitle
    var body: some View { ActiveTranscriptLabel(title: title.value) }
}

private struct SessionTitleWorkspace: View {
    let store: DesktopStore
    let navigation: DesktopNavigation

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if let session = store.selected {
                ChatRow(session: session).frame(width: 225).padding(.top, 6)
            }
            ChatWorkspace(inspector: navigation.inspector)
        }
        .font(DesktopFont.font(size: 13)).foregroundStyle(PanelColor.ink)
        .environment(store).environment(navigation)
    }
}

extension FilePreviewTests {
    func testRunningSessionGlintsOnlyOnSidebarAndHeaderText() async throws {
        let store = DesktopStore()
        store.selected = DesktopSession(["id": "active", "name": "Review project changes and run tests"], harness: .codex)
        store.messages = [ChatMessage(id: "reply", role: .assistant, text: "Sample reply", title: "")]
        let view = SessionTitleWorkspace(store: store, navigation: DesktopNavigation())
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .default)
        let window = window(view, size: CGSize(width: 920, height: 310))
        defer { window.orderOut(nil) }
        try await settle(window)
        let host = try XCTUnwrap(window.contentView)
        XCTAssertTrue(glintBands(in: host).isEmpty)
        store.selected?.active = true
        try await settle(window)
        let bands = glintBands(in: host)
        XCTAssertEqual(bands.count, 2)
        let spinner = try XCTUnwrap(descendants(of: host).first { $0 is OrbitLayers.OrbitView })
        XCTAssertTrue(glintBands(in: spinner).isEmpty)
        for (band, _) in bands {
            let sweep = try XCTUnwrap(band.animation(forKey: "sweep") as? CAKeyframeAnimation)
            let crossing = try XCTUnwrap(sweep.keyTimes?[1]).doubleValue * sweep.duration
            XCTAssertGreaterThan(crossing, 1.5)
            XCTAssertGreaterThan(band.bounds.width, try XCTUnwrap(band.superlayer).bounds.width / 2)
            band.removeAllAnimations()
        }

        func frame(at fraction: CGFloat) async throws -> NSBitmapImageRep {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (band, _) in bands {
                band.position.x = (band.superlayer?.bounds.width ?? 0) * fraction
            }
            CATransaction.commit()
            try await settle(window, 0.06)
            return try bitmap(in: window)
        }
        let resting = try await frame(at: -1)
        let dimmed = try await frame(at: 0.5)
        if ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] != nil {
            _ = try visibleText(in: window, snapshot: "session-title-glint")
        }
        let scale = CGFloat(dimmed.pixelsWide) / host.bounds.width
        for region in [30..<190, 235..<490] {
            var darker = 0, brighter = 0
            for y in 0..<Int(36 * scale) {
                for x in Int(CGFloat(region.lowerBound) * scale)..<Int(CGFloat(region.upperBound) * scale) {
                    let before = resting.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0
                    let after = dimmed.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0
                    if before > 0.95 && after < before - 0.1 { darker += 1 }
                    if after > before + 0.06 { brighter += 1 }
                }
            }
            XCTAssertGreaterThan(darker, 10)
            XCTAssertEqual(brighter, 0, "The sweep should never lighten the text or glow around it.")
        }
        store.selected?.active = false
        try await settle(window)
        XCTAssertTrue(glintBands(in: host).isEmpty)
    }
}
