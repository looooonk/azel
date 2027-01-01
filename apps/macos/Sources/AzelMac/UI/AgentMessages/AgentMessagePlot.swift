import SwiftUI

final class AgentMessagePlot: NSView {
    var log: AgentMessageLog? {
        didSet {
            refreshColors()
            if log?.revision.run != oldValue?.revision.run || log?.revision.filter != oldValue?.revision.filter {
                previews.removeAll()
            }
        }
    }
    var metrics = AgentGraphLayout(viewport: .zero, lanes: 1, rows: 0)
    var select: (Int?) -> Void = { _ in }
    var selected: Int?
    var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var colors: [NSColor] = []
    private var previews: [Int: (text: NSAttributedString, width: CGFloat)] = [:]
    private var palette = ThemePalette.standard(.dark)
    private var family: String?
    private var cwd = ""
    private var muted: NSColor { palette.secondaryInk.nsColor }
    private var canvas: NSColor { palette.canvas.nsColor }
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    private typealias Layout = AgentGraphLayout

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private final class MessageButton: NSAccessibilityElement {
        var activate: (() -> Void)?
        override func accessibilityPerformPress() -> Bool {
            activate?()
            return true
        }
    }

    override func accessibilityChildren() -> [Any]? {
        guard let log, let window else { return [] }
        return metrics.visibleRows(in: frame, count: log.rows.count).map { index in
            let row = log.rows[index]
            let top = Layout.header + CGFloat(index) * Layout.rowHeight - frame.minY
            let rect = NSRect(x: 0, y: top, width: bounds.width, height: Layout.rowHeight)
            let button = MessageButton()
            button.setAccessibilityParent(self)
            button.setAccessibilityRole(.button)
            button.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil)))
            let route = "\(log.lanes[row.from].name) to \(log.lanes[row.to].name)"
            button.setAccessibilityLabel("\(row.kind) from \(route), \(row.text.prefix(160))")
            button.activate = { [weak self] in self?.select(index) }
            return button
        }
    }

    func configure(palette: ThemePalette, family: String?, cwd: String) {
        guard self.palette != palette || self.family != family || self.cwd != cwd else { return }
        self.palette = palette
        self.family = family
        self.cwd = cwd
        previews.removeAll()
        refreshColors()
        needsDisplay = true
    }

    private func refreshColors() {
        colors = log?.lanes.map { lane in
            guard let swatch = lane.swatch else { return palette.ink.nsColor }
            return NSColor(ProjectPalette.color(swatch))
        } ?? []
    }

    private func row(at point: CGPoint) -> Int? {
        guard point.y >= Layout.header, let log else { return nil }
        let index = Int((point.y - Layout.header + frame.minY) / Layout.rowHeight)
        return log.rows.indices.contains(index) ? index : nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hovered = row(at: point)
        if point.y < Layout.header, point.x >= Layout.gutter, let lanes = log?.lanes {
            let lane = Int((point.x - Layout.gutter + frame.minX) / metrics.pitch)
            toolTip = lanes.indices.contains(lane) ? lanes[lane].name : nil
        } else if toolTip != nil { toolTip = nil }
    }

    override func mouseExited(with event: NSEvent) { hovered = nil }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = row(at: point), let row = log?.rows[index] else { return }
        window?.makeFirstResponder(self)
        let a = metrics.x(row.from), b = metrics.x(row.to)
        let arrow = Layout.header + CGFloat(index) * Layout.rowHeight + 14 - frame.minY
        let onLine = abs(point.y - arrow) < 10
        if onLine, point.x >= Layout.gutter, point.x < Layout.gutter + 20, min(a, b) < frame.minX + Layout.gutter + 7 {
            pan(to: min(a, b) - Layout.gutter - 20)
        } else if onLine, point.x > bounds.maxX - 24, max(a, b) > frame.maxX - 12 {
            pan(to: max(a, b) - bounds.width + 20)
        } else {
            select(selected == index ? nil : index)
        }
    }

    private func pan(to x: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        scroll.contentView.scroll(to: CGPoint(x: x, y: frame.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func keyDown(with event: NSEvent) {
        guard let log, !log.rows.isEmpty else { return }
        if event.charactersIgnoringModifiers == "\u{1b}" { select(nil); return }
        let visible = metrics.visibleRows(in: frame, count: log.rows.count)
        switch event.specialKey {
        case .leftArrow: pan(to: frame.minX - metrics.pitch)
        case .rightArrow: pan(to: frame.minX + metrics.pitch)
        case .downArrow: select(min(log.rows.count - 1, selected.map { $0 + 1 } ?? visible.lowerBound))
        case .upArrow: select(max(0, selected.map { $0 - 1 } ?? (visible.upperBound - 1)))
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let log else { return }
        canvas.setFill()
        bounds.fill()
        let rows = metrics.visibleRows(in: frame, count: log.rows.count)
        if previews.count > max(100, rows.count * 3) {
            previews = previews.filter { rows.contains($0.key) }
        }
        let left = Layout.gutter
        let header = Layout.header
        let end = min(bounds.maxY, header + CGFloat(log.rows.count) * Layout.rowHeight - frame.minY)
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: left, y: 0, width: max(0, bounds.width - left), height: bounds.height).clip()
        for (i, lane) in log.lanes.enumerated() {
            let x = metrics.x(i) - frame.minX
            let width = metrics.pitch
            guard x >= left + 7, x <= bounds.maxX - 12 else { continue }
            let color = colors[i]
            let named = width >= 64 && lane.name != lane.label
            let center = min(bounds.maxX - 14, max(left + 14, x))
            label(lane.label, x: center - width / 2, y: named ? 12 : 19, width: width, color: color, bold: true)
            if named {
                label(lane.name, x: x - width / 2 + 3, y: 28, width: width - 6, color: muted)
            }
            color.withAlphaComponent(0.23).setFill()
            NSRect(x: floor(x), y: header, width: 1, height: max(0, end - header)).fill()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x - 2.5, y: header - 3, width: 5, height: 5)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        label(log.rows.first?.date == nil ? "Order ↓" : "Time ↓", x: 0, y: 19, width: left, color: muted)
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: header, width: bounds.width, height: max(0, bounds.height - header)).clip()
        for index in rows {
            let row = log.rows[index]
            let y = header + CGFloat(index) * Layout.rowHeight - frame.minY
            let tint = colors[row.from]
            let fill = index == selected ? tint.withAlphaComponent(0.13)
                : index == hovered ? palette.hover.nsColor : .clear
            fill.setFill()
            NSBezierPath(roundedRect: NSRect(x: 4, y: y + 1, width: bounds.width - 8, height: Layout.rowHeight - 2),
                         xRadius: 6, yRadius: 6).fill()
            let time = row.date.map(clock.string(from:)) ?? "#\(row.sequence ?? (index + 1))"
            label(time, x: 0, y: y + 14, width: left, color: muted, digits: true)
            label(row.kind, x: 0, y: y + 32, width: left, color: row.kind == "Message" ? tint : muted)
            arrow(row, y: y + 14)
            caption(row, index: index, lanes: log.lanes, y: y + 32, fill: fill)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func arrow(_ row: AgentMessageLog.Row, y: CGFloat) {
        let x1 = metrics.x(row.from) - frame.minX, x2 = metrics.x(row.to) - frame.minX
        let left = Layout.gutter + 7, right = bounds.maxX - 12
        let source = colors[row.from], target = colors[row.to]
        let start = min(right, max(left, x1)), end = min(right, max(left, x2))
        let direction: CGFloat = x1 < x2 ? 1 : -1
        if abs(end - start) > 1 {
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: min(start, end), y: y - 1, width: abs(end - start), height: 2).clip()
            NSGradient(starting: source, ending: target)?.draw(from: CGPoint(x: start, y: y),
                                                               to: CGPoint(x: end, y: y), options: [])
            NSGraphicsContext.restoreGraphicsState()
        }
        if start == x1 {
            source.setFill()
            NSBezierPath(ovalIn: NSRect(x: start - 3.5, y: y - 3.5, width: 7, height: 7)).fill()
        }
        if end == x2 {
            let tip = NSBezierPath()
            tip.move(to: CGPoint(x: end, y: y))
            tip.line(to: CGPoint(x: end - direction * 7, y: y - 4.5))
            tip.line(to: CGPoint(x: end - direction * 7, y: y + 4.5))
            tip.close()
            target.setFill()
            tip.fill()
        }
        if abs(end - start) < 16 && start != end { return }
        if x1 != start || x2 != end {
            for side in [-1.0, 1.0] as [CGFloat] {
                let edge = side < 0 ? left : right
                guard (start == edge && x1 != start) || (end == edge && x2 != end) else { continue }
                let mark = NSBezierPath()
                for x in [edge, edge - side * 4] {
                    mark.move(to: CGPoint(x: x - side * 3, y: y - 3))
                    mark.line(to: CGPoint(x: x, y: y))
                    mark.line(to: CGPoint(x: x - side * 3, y: y + 3))
                }
                mark.lineWidth = 1.5
                (start == edge ? source : target).setStroke()
                mark.stroke()
            }
        }
    }

    private func label(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, color: NSColor,
                       bold: Bool = false, digits: Bool = false) {
        let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            : bold ? .systemFont(ofSize: 11, weight: .semibold) : DesktopFont.editorFont(size: 10.5) ?? .systemFont(ofSize: 10.5)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: NSRect(x: x, y: y - 7, width: width, height: 16),
                                withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private func preview(_ row: AgentMessageLog.Row, lanes: [AgentMessageLog.Lane]) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func append(_ value: String, _ color: NSColor, bold: Bool = false) {
            let font = bold ? NSFont.systemFont(ofSize: 11, weight: .medium)
                : DesktopFont.editorFont(size: 11) ?? .systemFont(ofSize: 11)
            text.append(NSAttributedString(string: value, attributes: [.foregroundColor: color, .font: font, .paragraphStyle: style]))
        }
        append(lanes[row.from].label, colors[row.from], bold: true)
        append(" → ", muted)
        append(lanes[row.to].label, colors[row.to], bold: true)
        append("   " + AgentPreview.summary(row.text, cwd: cwd), palette.ink.nsColor)
        return text
    }

    private func caption(_ row: AgentMessageLog.Row, index: Int, lanes: [AgentMessageLog.Lane], y: CGFloat, fill: NSColor) {
        if previews[index] == nil {
            let text = preview(row, lanes: lanes)
            previews[index] = (text, ceil(text.size().width))
        }
        guard let cached = previews[index] else { return }
        let rect = NSRect(x: Layout.gutter + 8, y: y - 7, width: max(0, bounds.width - Layout.gutter - 20), height: 15)
        var backing = rect
        backing.size.width = min(rect.width, cached.width)
        canvas.setFill()
        backing.fill()
        fill.setFill()
        backing.fill()
        cached.text.draw(in: rect)
    }
}
