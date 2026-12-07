import AppKit
import CoreText
import SwiftUI

/// Up to a hundred consecutive rows of one side of a diff: their backgrounds, change bars, and line
/// numbers, with the code in a single text view. A view per line made long diffs take seconds and
/// hundreds of megabytes to show, since every row of a diff is laid out whether or not it is visible.
struct PatchBlock: NSViewRepresentable {
    static let rowHeight: CGFloat = 18
    static let maximumRows = 100

    enum Change: Equatable { case removed, added }

    struct Line: Equatable {
        /// Line numbers for the gutter's columns. A side of a split diff shows only `first`.
        var first: Int?
        var second: Int?
        var change: Change?
        /// Highlighted code. Its characters match the line's text, which selection and copying index.
        var text: AttributedString
    }

    enum Content: Equatable {
        case lines([Line])
        /// Rows where this side of a split diff has no line.
        case hatch(Int)

        var rowCount: Int {
            switch self {
            case .lines(let lines): lines.count
            case .hatch(let count): count
            }
        }
    }

    let content: Content
    /// Gutter columns of line numbers: two for a unified diff, otherwise one.
    let numberColumns: Int
    /// Rows extend to at least this width, the visible width of the column.
    let minWidth: CGFloat
    var rows: DocumentSelection.Rows?
    @Environment(\.documentSelection) private var selection
    @Environment(\.selectionPath) private var path

    func makeNSView(context: Context) -> PatchBlockView { PatchBlockView() }

    func updateNSView(_ view: PatchBlockView, context: Context) {
        view.update(content, numberColumns: numberColumns, minWidth: minWidth,
                    palette: PatchBlockView.Palette(context.environment))
        view.text?.rows = rows
        view.text?.bind(selection, path: path)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PatchBlockView, context: Context) -> CGSize? {
        let height = CGFloat(content.rowCount) * Self.rowHeight
        // Hatching spans the column, which longer lines elsewhere can widen.
        if case .hatch = content, let width = proposal.width, width.isFinite {
            return CGSize(width: max(nsView.width, width), height: height)
        }
        return CGSize(width: nsView.width, height: height)
    }
}

final class PatchBlockView: NSView, NSLayoutManagerDelegate {
    struct Palette: Equatable {
        var ink: NSColor
        var secondaryInk: NSColor
        var line: NSColor
        var removed: NSColor
        var added: NSColor

        init(_ environment: EnvironmentValues) {
            let palette = environment.themePalette
            ink = palette.ink.nsColor
            secondaryInk = palette.secondaryInk.nsColor
            line = palette.line.nsColor
            func resolve(_ color: Color) -> NSColor {
                let value = color.resolve(in: environment)
                return NSColor(srgbRed: CGFloat(value.red), green: CGFloat(value.green), blue: CGFloat(value.blue),
                               alpha: CGFloat(value.opacity))
            }
            removed = resolve(.red)
            added = resolve(.green)
        }

        func color(_ change: PatchBlock.Change) -> NSColor { change == .removed ? removed : added }
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    /// The width of every printable ASCII character in `font`.
    private static let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
    private static let numberWidth: CGFloat = 36
    private static let barWidth: CGFloat = 3
    private static let textPadding: CGFloat = 6
    /// Characters other than the newlines between rows that TextKit breaks lines at. A line from Git can
    /// still hold them, such as the carriage return of a Windows line ending, and each would add a row
    /// that the gutter does not have.
    private static let breaks: Set<UInt16> = [0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029]

    private(set) var text: DocumentTextView?
    private var content = PatchBlock.Content.hatch(0)
    private var numberColumns = 1
    private var minWidth: CGFloat = 0
    private var palette: Palette?
    /// Width of each line's code, read from TextKit after layout.
    private var lineWidths: [CGFloat] = []
    private var longestLine: CGFloat = 0
    private var scale: CGFloat = 2
    /// The block's width: the column's, or the longest line's when that is wider.
    private(set) var width: CGFloat = 0

    override var isFlipped: Bool { true }

    private var textX: CGFloat {
        Self.barWidth + Self.numberWidth * CGFloat(numberColumns) + Self.textPadding
    }

    func update(_ content: PatchBlock.Content, numberColumns: Int, minWidth: CGFloat, palette: Palette) {
        let contentChanged = content != self.content || palette.ink != self.palette?.ink
        guard contentChanged || numberColumns != self.numberColumns || minWidth != self.minWidth
            || palette != self.palette else { return }
        let rows = self.content.rowCount, oldWidth = width
        self.numberColumns = numberColumns
        self.minWidth = minWidth
        self.palette = palette
        if contentChanged {
            self.content = content
            setText(palette.ink)
        }
        width = max(minWidth, longestLine > 0 ? textX + longestLine + Self.textPadding : 0)
        // SwiftUI measures the block again only when told its size changed.
        if rows != content.rowCount || oldWidth != width { invalidateIntrinsicContentSize() }
        needsLayout = true
        needsDisplay = true
    }

    private func setText(_ ink: NSColor) {
        guard case .lines(let lines) = content else {
            text?.removeFromSuperview()
            text = nil
            lineWidths = []
            longestLine = 0
            return
        }
        let texts = lines.map { Self.withoutBreaks(String($0.text.characters)) }
        let view = text ?? makeTextView()
        view.textStorage?.setAttributedString(Self.code(lines, texts: texts, ink: ink))
        // Only the blocks on screen need TextKit's layout, which draws them. Laying out every block to measure it
        // took most of the time to show a long diff.
        lineWidths = texts.contains { $0.contains("\t") } ? laidOutWidths(in: view) : texts.map(Self.width)
        longestLine = lineWidths.max() ?? 0
    }

    /// The lines' code as one AppKit string, in the block's font, with `ink` wherever highlighting gives no color.
    ///
    /// It is built from each line's runs. Converting the lines with Foundation took most of the time to show a
    /// diff, and it kept SwiftUI colors in attributes that AppKit ignores.
    /// - Parameter texts: The lines' characters, with the same UTF-16 offsets.
    private static func code(_ lines: [PatchBlock.Line], texts: [String], ink: NSColor) -> NSMutableAttributedString {
        let styled = NSMutableAttributedString(string: texts.joined(separator: "\n"), attributes: [.font: font, .foregroundColor: ink])
        styled.beginEditing()
        var start = 0
        for (line, text) in zip(lines, texts) {
            for run in line.text.runs {
                let foreground = run.appKit.foregroundColor, background = run.appKit.backgroundColor
                guard foreground != nil || background != nil else { continue }
                var range = NSRange(run.range, in: line.text)
                range.location += start
                if let foreground { styled.addAttribute(.foregroundColor, value: foreground, range: range) }
                if let background { styled.addAttribute(.backgroundColor, value: background, range: range) }
            }
            start += text.utf16.count + 1
        }
        styled.endEditing()
        return styled
    }

    private func makeTextView() -> DocumentTextView {
        let view = DocumentTextView.readOnly()
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = CGSize(width: 1_000_000, height: 1_000_000)
        view.layoutManager?.delegate = self
        addSubview(view)
        text = view
        return view
    }

    /// `text` with each character that would break a line swapped for a space, keeping every offset in place.
    private static func withoutBreaks(_ text: String) -> String {
        func breaks(_ unit: UInt16) -> Bool { (unit < 0x20 || unit >= 0x85) && Self.breaks.contains(unit) }
        guard text.utf16.contains(where: breaks) else { return text }
        return String(decoding: text.utf16.map { breaks($0) ? 0x20 : $0 }, as: UTF16.self)
    }

    /// The width TextKit lays out a line without a tab at, rounded up, without laying it out.
    ///
    /// Printable ASCII in the monospaced font is its length in advances. Core Text measures anything else as
    /// TextKit does, falling back to other fonts the same way.
    private static func width(_ text: String) -> CGFloat {
        if text.utf16.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) { return ceil(CGFloat(text.utf16.count) * advance) }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        return ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    /// Each line's width from TextKit's layout, which tab stops need.
    private func laidOutWidths(in view: DocumentTextView) -> [CGFloat] {
        guard let manager = view.layoutManager, let container = view.textContainer else { return [] }
        manager.ensureLayout(for: container)
        var widths: [CGFloat] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            widths.append(ceil(used.width))
        }
        return widths
    }

    override func layout() {
        super.layout()
        text?.frame = CGRect(x: textX, y: 0, width: max(1, longestLine), height: bounds.height)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Rows center their text to whole device pixels.
        guard let backing = window?.backingScaleFactor, backing != scale else { return }
        scale = backing
        if let palette { setText(palette.ink) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let palette else { return }
        let height = PatchBlock.rowHeight
        let first = min(content.rowCount, max(0, Int(dirtyRect.minY / height)))
        let rows = first..<max(first, min(content.rowCount, Int(ceil(dirtyRect.maxY / height))))
        guard case .lines(let lines) = content else {
            drawHatch(rows: rows, color: palette.line)
            return
        }
        for row in rows {
            let line = lines[row]
            let y = CGFloat(row) * height
            if let change = line.change {
                let color = palette.color(change)
                let used = row < lineWidths.count ? lineWidths[row] : 0
                color.withAlphaComponent(color.alphaComponent * 0.14).setFill()
                CGRect(x: 0, y: y, width: max(minWidth, textX + used + Self.textPadding), height: height).fill()
                color.setFill()
                CGRect(x: 0, y: y, width: Self.barWidth, height: height).fill()
            }
            let tint = line.change.map(palette.color) ?? palette.secondaryInk
            let numbers = numberColumns == 2 ? [line.first, line.second] : [line.first]
            for (column, number) in numbers.enumerated() {
                guard let number else { continue }
                let label = NSAttributedString(string: String(number), attributes: [.font: Self.font, .foregroundColor: tint])
                let size = label.size()
                // Centered like SwiftUI text: its size rounded up and its origin to whole device pixels.
                let x = Self.barWidth + Self.numberWidth * CGFloat(column) + (Self.numberWidth - pixels(size.width, .up)) / 2
                label.draw(at: CGPoint(x: pixels(x), y: y + pixels((height - pixels(size.height, .up)) / 2)))
            }
        }
    }

    private func pixels(_ value: CGFloat, _ rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> CGFloat {
        (value * scale).rounded(rule) / scale
    }

    /// Diagonal lines that continue across rows, as one pattern for the whole run.
    private func drawHatch(rows: Range<Int>, color: NSColor) {
        guard !rows.isEmpty else { return }
        let height = PatchBlock.rowHeight
        let top = CGFloat(rows.lowerBound) * height, bottom = CGFloat(rows.upperBound) * height
        let hatch = NSBezierPath()
        // Lines start every 6 points along each row's bottom edge, so they continue across rows and redraws.
        var x = -(bottom - top)
        while x < bounds.width {
            hatch.move(to: CGPoint(x: x, y: bottom))
            hatch.line(to: CGPoint(x: x + (bottom - top), y: top))
            x += 6
        }
        hatch.lineWidth = 1
        color.setStroke()
        NSRect(x: 0, y: top, width: bounds.width, height: bottom - top).clip()
        hatch.stroke()
    }

    /// Gives every line the diff's row height, with its text where a single centered line would sit.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        let inset = pixels((PatchBlock.rowHeight - ceil(lineFragmentRect.pointee.height)) / 2)
        baselineOffset.pointee += inset
        lineFragmentRect.pointee.size.height = PatchBlock.rowHeight
        lineFragmentUsedRect.pointee.size.height = PatchBlock.rowHeight
        return true
    }
}
