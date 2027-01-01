import SwiftUI

struct AgentMessageGraph: NSViewRepresentable {
    let log: AgentMessageLog
    @Binding var selected: Int?
    let latest: Int
    let live: Bool
    let cwd: String

    func makeNSView(context: Context) -> AgentMessageScroll { AgentMessageScroll() }

    func updateNSView(_ scroll: AgentMessageScroll, context: Context) {
        scroll.plot.select = { [binding = $selected] in binding.wrappedValue = $0 }
        scroll.plot.configure(palette: context.environment.themePalette, family: DesktopFont.family, cwd: cwd)
        scroll.update(log, selection: selected, latest: latest, live: live)
    }
}

struct AgentGraphLayout {
    static let header: CGFloat = 46
    static let gutter: CGFloat = 68
    static let rowHeight: CGFloat = 48
    static let minPitch: CGFloat = 34
    let pitch: CGFloat
    let size: CGSize

    init(viewport: CGSize, lanes: Int, rows: Int) {
        let columns = CGFloat(max(1, lanes))
        pitch = max(Self.minPitch, (viewport.width - Self.gutter - 8) / columns)
        size = CGSize(width: max(viewport.width, Self.gutter + 8 + Self.minPitch * columns),
                      height: max(viewport.height, Self.header + Self.rowHeight * CGFloat(rows) + 6))
    }

    func x(_ lane: Int) -> CGFloat { Self.gutter + pitch * (CGFloat(lane) + 0.5) }

    func visibleRows(in rect: CGRect, count: Int) -> Range<Int> {
        let start = min(count, max(0, Int(rect.minY / Self.rowHeight)))
        let end = min(count, Int(ceil((rect.maxY - Self.header) / Self.rowHeight)))
        return start..<max(start, end)
    }
}

/// The document defines the native scroll range. Only the viewport has a drawing surface,
/// so an arbitrarily long run never needs a document-sized layer or a view per message.
final class AgentMessageScroll: NSScrollView {
    private final class Sheet: NSView { override var isFlipped: Bool { true } }
    let plot = AgentMessagePlot()
    private var latest: Int?
    private var follow = false
    private var reveal: Int?
    private var resetting = false

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        documentView = Sheet()
        documentView?.addSubview(plot)
        plot.setAccessibilityElement(true)
        plot.setAccessibilityRole(.list)
        plot.setAccessibilityLabel("Agent messages")
        plot.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited,
                                           .activeInKeyWindow, .inVisibleRect], owner: plot))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ log: AgentMessageLog, selection: Int?, latest: Int, live: Bool) {
        let old = plot.log
        let reset = old?.revision.run != log.revision.run || old?.revision.filter != log.revision.filter
        let jump = self.latest != nil && self.latest != latest
        self.latest = latest
        if old !== log || jump {
            let atEnd = contentView.bounds.maxY >= (documentView?.frame.height ?? 0) - 3
            follow = jump || (reset ? live : atEnd && selection == nil)
            resetting = reset
            if old !== log { plot.log = log }
            plot.needsDisplay = true
            needsLayout = true
        }
        if selection != plot.selected {
            plot.selected = selection
            plot.needsDisplay = true
            reveal = selection
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard let log = plot.log, let sheet = documentView, contentSize.height > 0 else { return }
        let layout = AgentGraphLayout(viewport: contentSize, lanes: log.lanes.count, rows: log.rows.count)
        plot.metrics = layout
        let previous = contentView.bounds
        if sheet.frame.size != layout.size { sheet.setFrameSize(layout.size) }
        var position = resetting ? CGPoint.zero : previous.origin
        if follow { position.y = layout.size.height - previous.height }
        if let reveal {
            let top = CGFloat(reveal) * AgentGraphLayout.rowHeight
            let bottom = top + AgentGraphLayout.rowHeight + AgentGraphLayout.header
            position.y = min(top, max(position.y, bottom - previous.height))
        }
        follow = false
        resetting = false
        reveal = nil
        contentView.scroll(to: position)
        reflectScrolledClipView(contentView)
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if plot.frame != clip.bounds {
            plot.frame = clip.bounds
            plot.hovered = nil
            plot.needsDisplay = true
        }
    }
}
