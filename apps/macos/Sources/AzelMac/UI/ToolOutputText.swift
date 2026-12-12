import AppKit
import SwiftUI

/// Reserve native scrollbar lanes so a drag starts in either a scroller or
/// the text view, even on Macs configured to overlay scrollbars on content.
struct ToolOutputText: NSViewRepresentable {
    let value: String
    let label: String
    let maxHeight: CGFloat

    final class Pane: NSScrollView {
        let text = ToolLogTextView(usingTextLayoutManager: false)

        override init(frame: NSRect) {
            super.init(frame: frame)
            drawsBackground = false
            borderType = .noBorder
            scrollerStyle = .legacy
            autohidesScrollers = true
            hasHorizontalScroller = true
            hasVerticalScroller = true
            horizontalScroller?.controlSize = .small
            verticalScroller?.controlSize = .small

            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            text.textContainerInset = .zero
            text.textContainer?.lineFragmentPadding = 0
            text.textContainer?.widthTracksTextView = false
            text.textContainer?.containerSize = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
            // The pane sizes the text independently of how far TextKit has drawn.
            text.layoutManager?.backgroundLayoutEnabled = false
            text.isVerticallyResizable = false
            text.isHorizontallyResizable = false
            documentView = text
        }

        required init?(coder: NSCoder) { nil }

        /// The text the pane shows. Comparing with it skips reading the text view's storage back as a string.
        private var shown: String?

        func updateDocument(_ value: String) {
            guard value != shown || text.frame.isEmpty else { return }
            guard let font = text.font, let manager = text.layoutManager, let container = text.textContainer,
                  let storage = text.textStorage else { return }
            let whole = value as NSString
            let previous = NSRange(location: 0, length: storage.length)
            if let shown, storage.length > 0, whole.length > storage.length,
               whole.compare(shown, options: .literal, range: previous) == .orderedSame {
                // Replacing the entire string lost the reader's selection and
                // invalidated layout even when only one line had been added.
                let suffix = whole.substring(from: storage.length)
                let attributes = storage.attributes(at: 0, effectiveRange: nil)
                storage.append(NSAttributedString(string: suffix, attributes: attributes))
                if text.lines?.append(suffix) != true { text.lines = nil }
            } else {
                var lines = ToolOutputLines(advance: Self.advance(of: font), lineHeight: manager.defaultLineHeight(for: font))
                text.lines = !value.isEmpty && lines.append(value) ? lines : nil
                text.string = value
            }
            shown = value
            text.setFrameSize(text.lines?.size ?? Self.laidOutSize(manager, container))
        }

        /// The size of the text laid out whole. The empty line after a final line break spans the unbounded
        /// container, which scrolled 10 million points, so it adds only its height.
        static func laidOutSize(_ manager: NSLayoutManager, _ container: NSTextContainer) -> CGSize {
            manager.ensureLayout(for: container)
            var widest: CGFloat = 0, bottom = manager.extraLineFragmentUsedRect.maxY
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
                widest = max(widest, used.maxX)
                bottom = max(bottom, used.maxY)
            }
            return CGSize(width: ceil(widest) + 1, height: ceil(bottom))
        }

        /// The size `value` lays out at, counted from its characters, or nil when it holds characters the count
        /// can't measure: any outside printable ASCII, which may come from another font, besides tabs and line breaks,
        /// or a tab past the last tab stop, which breaks its line.
        /// - Parameters:
        ///   - advance: The width of each character in the pane's monospaced font.
        ///   - lineHeight: The height of each line.
        static func size(of value: String, advance: CGFloat, lineHeight: CGFloat) -> CGSize? {
            guard !value.isEmpty else { return nil }
            var lines = ToolOutputLines(advance: advance, lineHeight: lineHeight)
            return lines.append(value) ? lines.size : nil
        }

        private static func advance(of font: NSFont) -> CGFloat {
            ("0" as NSString).size(withAttributes: [.font: font]).width
        }
    }

    func makeNSView(context: Context) -> Pane { Pane(frame: .zero) }

    func updateNSView(_ pane: Pane, context: Context) {
        pane.updateDocument(value)
        let ink = context.environment.themePalette.secondaryInk.nsColor
        if pane.text.textColor != ink { pane.text.textColor = ink }
        pane.text.setAccessibilityLabel(label)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView pane: Pane, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let size = pane.text.frame.size
        let lane = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        let available = width - (size.height > maxHeight ? lane : 0)
        return CGSize(width: width, height: min(maxHeight, max(18, size.height + (size.width > available ? lane : 0))))
    }
}
