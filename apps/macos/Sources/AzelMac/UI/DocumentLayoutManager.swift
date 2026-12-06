import AppKit

/// Draws a selection that spans several document text views in one color.
final class DocumentLayoutManager: NSLayoutManager {
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: NSColor) {
        // TextKit draws only the first responder's selection as active. The rest
        // of a selection dragged across sibling views matches it.
        let inactive = color == .unemphasizedSelectedContentBackgroundColor || color == .unemphasizedSelectedTextBackgroundColor
        let fill = inactive && sharesActiveSelection ? .selectedTextBackgroundColor : color
        // TextKit fills with the context's current color, which it set from `color`.
        if fill != color { fill.setFill() }
        super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: fill)
    }

    private var sharesActiveSelection: Bool {
        guard let view = firstTextView as? DocumentTextView, let selection = view.selection,
              let window = view.window, window.isKeyWindow,
              let responder = window.firstResponder as? DocumentTextView else { return false }
        return responder.selection === selection
    }
}
