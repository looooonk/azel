import AppKit

extension NSAttributedString.Key {
    /// The full-width fill behind code lines in a draft.
    static let codeBlockBackground = Self("AzelCodeBlockBackground")
    /// The fill behind inline code, drawn at the code's own glyph height rather than its line's.
    static let inlineCodeBackground = Self("AzelInlineCodeBackground")
}

/// Draws a selection that spans several document text views in one color, and
/// fits inline code backgrounds to their glyphs instead of the line fragment,
/// which also holds taller prose and the paragraph's line spacing.
final class DocumentLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if firstTextView is MessageEditor.Editor {
            drawCodeBlocks(in: glyphsToShow, at: origin)
        }
        drawInlineCode(in: glyphsToShow, at: origin)
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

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

    private func drawCodeBlocks(in glyphs: NSRange, at origin: NSPoint) {
        guard let storage = textStorage else { return }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(.codeBlockBackground, in: characters) { value, range, _ in
            guard let color = value as? NSColor else { return }
            color.setFill()
            let code = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: code) { line, _, _, _, _ in
                line.offsetBy(dx: origin.x, dy: origin.y).fill()
            }
            // An open fence includes the trailing newline. The empty line
            // after it has no glyphs for the enumeration above.
            if NSMaxRange(range) == storage.length, !extraLineFragmentRect.isEmpty {
                extraLineFragmentRect.offsetBy(dx: origin.x, dy: origin.y).fill()
            }
        }
    }

    private func drawInlineCode(in glyphs: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, let container = textContainers.first else { return }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(.inlineCodeBackground, in: characters) { value, range, _ in
            guard let color = value as? NSColor,
                  let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
            let code = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            color.setFill()
            // A wrapped span gets one box per line.
            enumerateLineFragments(forGlyphRange: code) { line, _, _, lineGlyphs, _ in
                let run = NSIntersectionRange(lineGlyphs, code)
                guard run.length > 0 else { return }
                let baseline = line.minY + self.location(forGlyphAt: run.location).y
                var box = self.boundingRect(forGlyphRange: run, in: container)
                box.origin.y = baseline - font.ascender
                box.size.height = font.ascender - font.descender
                NSBezierPath(roundedRect: box.offsetBy(dx: origin.x, dy: origin.y), xRadius: 3, yRadius: 3).fill()
            }
        }
    }
}
