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
            documentView = text
        }

        required init?(coder: NSCoder) { nil }

        func updateDocument(_ value: String) {
            guard text.string != value || text.frame.isEmpty else { return }
            text.string = value
            guard let manager = text.layoutManager, let container = text.textContainer else { return }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container).union(manager.extraLineFragmentUsedRect)
            text.setFrameSize(CGSize(width: ceil(used.maxX) + 1, height: ceil(used.maxY)))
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
