import XCTest
@testable import AzelMac

final class HelpTextTests: XCTestCase {
    func testTrailingShortcutsBecomeKeyChips() {
        XCTAssertTrue(HelpText.split("Dictate ⇧⌘D") == ("Dictate", "⇧⌘D"))
        XCTAssertTrue(HelpText.split("New tab ⌘T") == ("New tab", "⌘T"))
        XCTAssertTrue(HelpText.split("Send  ⌘↩") == ("Send", "⌘↩"))
    }

    func testPlainTextStaysWhole() {
        for text in ["", "Send message (Return)", "⌘T", "Press ⌘ to", "Mixed ⌘D⇧", "Only modifiers ⇧⌘", "Close"] {
            XCTAssertTrue(HelpText.split(text) == (text, nil), text)
        }
    }
}
