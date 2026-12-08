import AppKit
import SwiftUI

/// Reserve native scrollbar lanes so a drag starts in either a scroller or
/// the text view, even on Macs configured to overlay scrollbars on content.
struct ToolOutputText: NSViewRepresentable {
    let value: String
    let label: String
    let maxHeight: CGFloat

    final class Pane: NSScrollView {
        let text = NSTextView(usingTextLayoutManager: false)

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
            // The pane sizes the text itself. The layout manager lays out the lines up to those it draws, and the rest
            // while the app is idle, which would otherwise shrink the text to the lines laid out so far.
            text.isVerticallyResizable = false
            text.isHorizontallyResizable = false
            documentView = text
        }

        required init?(coder: NSCoder) { nil }

        /// The text the pane shows. Comparing with it skips reading the text view's storage back as a string.
        private var shown: String?

        func updateDocument(_ value: String) {
            guard value != shown || text.frame.isEmpty else { return }
            shown = value
            text.string = value
            guard let font = text.font, let manager = text.layoutManager, let container = text.textContainer else { return }
            // Laying out all of a 4 MB output to size it took 440 ms.
            if let size = Self.size(of: value, advance: Self.advance(of: font), lineHeight: manager.defaultLineHeight(for: font)) {
                text.setFrameSize(size)
                return
            }
            text.setFrameSize(Self.laidOutSize(manager, container))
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
            // Output bridged from JSON reads a character at a time through Core Foundation, ten times slower than
            // copying runs of it out.
            let string = value as NSString
            var lines = Lines(advance: advance)
            var buffer = [unichar](repeating: 0, count: min(string.length, 16_384))
            var location = 0
            while location < string.length {
                let count = min(buffer.count, string.length - location)
                string.getCharacters(&buffer, range: NSRange(location: location, length: count))
                for unit in buffer[..<count] where !lines.add(unit) { return nil }
                location += count
            }
            return CGSize(width: ceil(lines.widest) + 1, height: ceil(CGFloat(lines.count) * lineHeight))
        }

        /// Text measured a character at a time, as the pane lays it out: in unwrapped lines of monospaced characters.
        private struct Lines {
            let advance: CGFloat
            private(set) var count = 1
            private(set) var widest: CGFloat = 0
            private var x: CGFloat = 0
            private var afterReturn = false

            init(advance: CGFloat) { self.advance = advance }

            /// Adds `unit` to the text, or returns false for a character whose width the count can't tell.
            mutating func add(_ unit: unichar) -> Bool {
                defer { afterReturn = unit == 0x0D }
                switch unit {
                case 0x0A:
                    // A carriage return and the line feed after it end one line.
                    if !afterReturn { count += 1 }
                    widest = max(widest, x); x = 0
                case 0x0D:
                    count += 1
                    widest = max(widest, x); x = 0
                case 0x09:
                    guard let stop = tabStops.first(where: { $0 > x }) else { return false }
                    x = stop
                case 0x20..<0x7F:
                    x += advance
                default:
                    return false
                }
                widest = max(widest, x)
                return true
            }
        }

        private static let tabStops = NSParagraphStyle.default.tabStops.map(\.location)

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
