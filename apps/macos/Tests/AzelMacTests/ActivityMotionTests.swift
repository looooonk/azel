import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testActiveLabelGlintShowsOnlyThroughTheLabel() async throws {
        let label = ActiveTranscriptLabel(title: "Working").padding(10)
            .environment(DesktopPreferences(directory: try directory())).environment(\.desktopMotion, .default)
        let window = window(label, size: CGSize(width: 160, height: 40))
        defer { window.orderOut(nil) }
        try await settle(window, 0.3)
        let content = try XCTUnwrap(window.contentView)
        let band = try XCTUnwrap(descendants(of: content).lazy
            .compactMap { ($0 as? LayerMotionView)?.layer?.mask?.sublayers?.first as? CAGradientLayer }.first)
        band.removeAllAnimations()
        func image(glintAt x: CGFloat) async throws -> NSBitmapImageRep {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            band.position.x = x
            CATransaction.commit()
            try await settle(window, 0.05)
            return try bitmap(in: window)
        }
        func brightness(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
            guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
            return max(color.redComponent, color.greenComponent, color.blueComponent)
        }
        let bare = try await image(glintAt: -1_000)
        let background = brightness(bare, 0, 0)
        // Over the orbit mark, then over the text. A flipped or misplaced mask lights the panel around them.
        for x in [7.5, 40] {
            let lit = try await image(glintAt: x)
            var shown = 0, stray: [CGPoint] = []
            for y in 0..<bare.pixelsHigh {
                for column in 0..<bare.pixelsWide where brightness(lit, column, y) - brightness(bare, column, y) > 0.03 {
                    shown += 1
                    if abs(brightness(bare, column, y) - background) < 0.01 { stray.append(CGPoint(x: column, y: y)) }
                }
            }
            XCTAssertGreaterThan(shown, 10, "The glint at \(x) lit nothing")
            XCTAssertTrue(stray.isEmpty, "The glint at \(x) lit the panel at \(stray.prefix(8))")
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
        func sweep() throws -> (width: CGFloat, end: CGFloat) {
            let view = try XCTUnwrap(descendants(of: content).first {
                ($0 as? LayerMotionView)?.layer?.mask?.sublayers?.first is CAGradientLayer
            })
            let band = try XCTUnwrap(view.layer?.mask?.sublayers?.first)
            let animation = try XCTUnwrap(band.animation(forKey: "sweep") as? CAKeyframeAnimation)
            let end = try XCTUnwrap(animation.values?.last as? CGFloat)
            return (view.bounds.width, end - band.bounds.width / 2)
        }
        let short = try sweep()
        XCTAssertEqual(short.end, short.width, accuracy: 0.5)
        title.value = "Working through a much longer description"
        try await settle(window, 0.3)
        let long = try sweep()
        XCTAssertGreaterThan(long.width, short.width + 100)
        XCTAssertEqual(long.end, long.width, accuracy: 0.5, "The glint stops short of the longer title")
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
