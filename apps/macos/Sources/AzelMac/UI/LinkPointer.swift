import AppKit
import SwiftUI

extension View {
    func linkPointer() -> some View { modifier(LinkPointer()) }
}

private struct LinkPointer: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(enabled ? .link : nil)
        } else {
            content.background { if enabled { LinkCursorArea() } }
        }
    }
}

/// On macOS 14 let AppKit manage cursor changes without intercepting the button's clicks.
private struct LinkCursorArea: NSViewRepresentable {
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}

    final class Area: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: .pointingHand)
        }
    }
}
