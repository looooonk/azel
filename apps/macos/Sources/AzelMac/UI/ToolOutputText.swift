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
            text.font = text.outputFont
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

        /// A literal NSString prefix comparison can transcode both entire
        /// logs on every small update. Compare their original bytes instead.
        /// A composed character can be rewritten without changing equality.
        private func suffix(of value: String) -> String? {
            guard var old = shown, !old.isEmpty else { return nil }
            var new = value
            return old.withUTF8 { prefix in
                new.withUTF8 { bytes in
                    guard bytes.count >= prefix.count, let a = prefix.baseAddress, let b = bytes.baseAddress,
                          a == b || memcmp(a, b, prefix.count) == 0 else { return nil }
                    return String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
                }
            }
        }

        func updateDocument(_ value: String) {
            guard let manager = text.layoutManager, let container = text.textContainer,
                  let storage = text.textStorage else { return }
            let threshold = ToolOutputLines.sliceThreshold
            if let suffix = suffix(of: value) {
                if suffix.isEmpty { return }
                // Replacing the entire string lost the reader's selection and
                // invalidated layout even when only one line had been added.
                let previous = storage.length
                storage.append(NSAttributedString(string: suffix, attributes: text.outputAttributes))
                // An unusual line in a small log can still be cheap to measure
                // in isolation once enough regular lines have arrived.
                if text.lines == nil && previous < threshold && storage.length >= threshold {
                    text.lines = makeIndex(manager)
                }
            } else {
                if value.isEmpty && shown?.isEmpty == true { return }
                storage.setAttributedString(NSAttributedString(string: value, attributes: text.outputAttributes))
                text.lines = value.isEmpty ? nil : makeIndex(manager)
            }
            if text.lines?.update(from: storage.mutableString) == false { text.lines = nil }
            shown = value
            text.setFrameSize(text.lines?.size ?? Self.laidOutSize(manager, container))
        }

        private func makeIndex(_ manager: NSLayoutManager) -> ToolOutputLines {
            let font = text.outputFont
            return ToolOutputLines(advance: Self.advance(of: font), lineHeight: manager.defaultLineHeight(for: font), font: font)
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
