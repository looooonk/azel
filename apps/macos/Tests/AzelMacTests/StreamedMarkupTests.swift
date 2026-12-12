import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

extension FilePreviewTests {
    func testDisplayEquationsKeepTheirIdentityAcrossDeltasAndUpdateWhenEdited() async throws {
        let prefix = "$$x_1$$\n\n$$x_2$$\n\nAfter"
        let first = TranscriptMarkup(source: prefix, cwd: "/tmp")
        let next = TranscriptMarkup(source: prefix + " those", cwd: "/tmp")
        XCTAssertEqual(first.equations, next.equations)
        XCTAssertEqual(first.source + " those", next.source)
        let key = try XCTUnwrap(first.equations.first { $0.value == "x_1" }?.key)
        let literal = "\n\n```" + key + "\nsample\n```"
        let collision = TranscriptMarkup(source: prefix + literal, cwd: "/tmp")
        XCTAssertNil(collision.equations[key])
        XCTAssertTrue(collision.source.hasSuffix(literal))

        let root = try directory()
        let store = DesktopStore()
        let view = TranscriptView().environment(store).environment(DesktopPreferences(directory: root))
        let window = window(view)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        for variable in ["x", "y", "x"] {
            let text = prefix.replacingOccurrences(of: "x_1", with: variable + "_1")
            store.messages = [ChatMessage(id: "answer", role: .assistant, text: text, title: "")]
            try await settle(window)
            var selections: [String] = []
            for view in descendants(of: host) {
                guard let text = view as? DocumentTextView, let storage = text.textStorage, storage.length > 0 else { continue }
                if let latex = storage.attribute(.selectionReplacement, at: 0, effectiveRange: nil) as? String {
                    selections.append(latex)
                    let image = try XCTUnwrap(text.subviews.compactMap { ($0 as? NSImageView)?.image }.first)
                    XCTAssertEqual(image.accessibilityDescription, latex)
                }
            }
            XCTAssertEqual(selections.sorted(), [variable + "_1", "x_2"].sorted())
        }
    }
}
