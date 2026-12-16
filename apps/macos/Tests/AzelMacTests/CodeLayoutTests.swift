import AppKit
import SwiftUI
import XCTest
@testable import AzelMac

@MainActor
final class CodeLayoutTests: XCTestCase {
    func testLongCodeUsesTheSameSizeAsTextKitBeforeAndAfterWrapping() throws {
        let snippet = (1...251).map { index in
            index.isMultiple(of: 8) ? "" : "    let value_\(index) = read(item: \(index)) // \(String(repeating: "*", count: index % 25))"
        }.joined(separator: "\n")
        for size: CGFloat in [11, 13, 15, 18] {
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            let text = NSAttributedString(string: snippet, attributes: [.font: font])
            let view = DocumentTextView.readOnly()
            view.textStorage?.setAttributedString(text)
            let ideal = try XCTUnwrap(DocumentTextView.codeSize(text))
            for width in [1_000, ideal.width, ideal.width - 1, 339.75] {
                let constrained = (width * 2).rounded(.down) / 2
                let rect = text.boundingRect(with: CGSize(width: constrained, height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading])
                let expected = CGSize(width: min(constrained, ceil(rect.width)), height: ceil(rect.height))
                let proposal = ProposedViewSize(width: width, height: nil)
                XCTAssertEqual(view.measured(proposal, scale: 2, plainCode: true), expected, "size \(size), width \(width)")
            }
        }
    }

    func testSpecialCharactersAndTrailingWhitespaceStillUseTextKit() {
        let rows = String(repeating: "    value = 42\n", count: 200)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for other in ["\tindent", "日本語", "a\u{301}", "🙂", "\r\na", "spaces   ", "end\n"] {
            let text = NSAttributedString(string: rows + other, attributes: [.font: font])
            XCTAssertNil(DocumentTextView.codeSize(text))
        }
    }
}
