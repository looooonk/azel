import AppKit
import SwiftUI

/// Measure the whole drag in window coordinates. The divider itself moves
/// underneath the pointer, and it can disappear before mouse-up.
struct WorkspaceDivider: View {
    var reset: (() -> Void)?
    let drag: (CGFloat) -> Void

    var body: some View {
        Rectangle().fill(PanelColor.line).frame(width: 1)
            .overlay { Handle(reset: reset, drag: drag).frame(width: 8) }
            .zIndex(1)
    }

    private struct Handle: NSViewRepresentable {
        var reset: (() -> Void)?
        let drag: (CGFloat) -> Void

        func makeNSView(context: Context) -> DividerView { DividerView() }

        func updateNSView(_ view: DividerView, context: Context) {
            view.reset = reset
            view.drag = drag
        }
    }

    private final class DividerView: NSView {
        var reset: (() -> Void)?
        var drag: ((CGFloat) -> Void)?
        private var move: ((CGFloat) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            move = nil
            if event.clickCount == 2, let reset {
                reset()
                return
            }
            let start = event.locationInWindow.x
            // Retain the width at mouse-down even as SwiftUI updates the view.
            if let drag { move = { drag($0 - start) } }
        }

        override func mouseDragged(with event: NSEvent) { move?(event.locationInWindow.x) }
        override func mouseUp(with event: NSEvent) { move = nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            move = nil
            super.viewWillMove(toWindow: newWindow)
        }
    }
}
