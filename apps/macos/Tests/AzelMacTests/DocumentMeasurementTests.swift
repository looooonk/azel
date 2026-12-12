import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testNativeTextMeasurementFitsLongWrappedText() throws {
        let view = DocumentTextView.readOnly()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        let code = NSFont.monospacedSystemFont(ofSize: 16.74, weight: .regular)
        let body = NSFont.systemFont(ofSize: 15)
        for (text, font) in [("macOSApp.swift", code),
                             (String(repeating: "0123456789-abc…", count: 10), code),
                             (String(repeating: "a b. word. ", count: 18), code),
                             (String(repeating: "Text with a few longer words. ", count: 6), body)] {
            let styled = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
            view.textStorage?.setAttributedString(styled)
            let container = try XCTUnwrap(view.textContainer)
            let manager = try XCTUnwrap(view.layoutManager)
            for scale: CGFloat in [1, 2] {
                for width in stride(from: 24.0, through: 460.0, by: 1.37) {
                    let proposal = ProposedViewSize(width: width, height: nil)
                    let size = try XCTUnwrap(view.measured(proposal, scale: scale))
                    let aligned = floor(size.width * scale) / scale
                    view.setFrameSize(CGSize(width: aligned, height: size.height))
                    manager.ensureLayout(for: container)
                    let actual = manager.usedRect(for: container)
                    XCTAssertLessThanOrEqual(actual.height, size.height + 1, "\(width) pt at \(scale)x")
                }
            }
        }
    }
}
