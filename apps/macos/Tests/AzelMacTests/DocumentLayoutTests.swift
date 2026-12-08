import AppKit
import XCTest
@testable import AzelMac

@MainActor
final class DocumentLayoutTests: XCTestCase {
    func testInlineCodeBackgroundFitsItsGlyphsOnEveryWrappedLine() throws {
        _ = NSApplication.shared
        let text = DocumentTextView.readOnly()
        text.frame = CGRect(x: 0, y: 0, width: 120, height: 160)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 8
        let body = NSFont.systemFont(ofSize: 16)
        let code = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let content = NSMutableAttributedString(string: "Run the ", attributes: [.font: body, .paragraphStyle: paragraph])
        content.append(NSAttributedString(string: "wrapped code span", attributes: [
            .font: code, .paragraphStyle: paragraph, .inlineCodeBackground: NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1),
        ]))
        content.append(NSAttributedString(string: " today", attributes: [.font: body, .paragraphStyle: paragraph]))
        text.textStorage?.setAttributedString(content)
        let window = NSWindow(contentRect: text.frame.offsetBy(dx: -12000, dy: 0), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = text
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        let layout = try XCTUnwrap(text.layoutManager)
        let span = layout.glyphRange(forCharacterRange: (content.string as NSString).range(of: "wrapped code span"), actualCharacterRange: nil)
        var lines: [CGRect] = []
        layout.enumerateLineFragments(forGlyphRange: span) { rect, _, _, _, _ in lines.append(rect) }
        XCTAssertGreaterThan(lines.count, 1, "The span wraps.")
        let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: text.bounds))
        text.cacheDisplay(in: text.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / text.bounds.width
        for line in lines {
            let rows = (Int(line.minY * scale)..<Int(line.maxY * scale)).filter { y in
                stride(from: 0, to: bitmap.pixelsWide, by: 2).contains { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.redComponent > 0.8 && color.greenComponent < 0.35 && color.blueComponent < 0.35
                }
            }
            let height = CGFloat(try XCTUnwrap(rows.max()) - XCTUnwrap(rows.min()) + 1) / scale
            XCTAssertEqual(height, code.ascender - code.descender, accuracy: 1.5, "Line \(line)")
        }
    }

    /// A text view outside a clip view watched every view's frame, so each view that moved called every text view.
    func testTextViewsLeaveOtherViewsFramesAlone() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -12000, y: 0, width: 600, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let content = try XCTUnwrap(window.contentView)
        let mover = NSView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        content.addSubview(mover)
        /// The least time a move took, of a few runs of moves.
        func move() -> Duration {
            (0..<5).map { _ in
                let start = ContinuousClock.now
                for index in 0..<400 { mover.setFrameOrigin(CGPoint(x: 0, y: index % 50)) }
                return (ContinuousClock.now - start) / 400
            }.min()!
        }
        let alone = move()
        // As SwiftUI hosts them, joining a host before the host joins the window.
        let host = NSView(frame: content.bounds)
        var texts = (0..<300).map { _ in DocumentTextView.readOnly() }
        texts.forEach(host.addSubview)
        content.addSubview(host)
        // Joining a view already in the window.
        texts += (0..<300).map { _ in DocumentTextView.readOnly() }
        texts[300...].forEach(content.addSubview)
        try await Task.sleep(for: .milliseconds(20))
        // Each text view watching added about 0.1 µs to every move: 60 µs for these.
        XCTAssertLessThan(move() - alone, .microseconds(10))
    }
}
