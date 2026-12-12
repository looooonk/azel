import AppKit

/// Unwrapped, monospaced text for which we can calculate the exact line
/// positions. Keep only every eighth offset, even for mostly empty lines.
struct ToolOutputLines {
    private let advance: CGFloat
    private let lineHeight: CGFloat
    private var count = 1
    private var widest: CGFloat = 0
    private var x: CGFloat = 0
    private var afterReturn = false
    private(set) var length = 0
    private static let tabStops = NSParagraphStyle.default.tabStops.map(\.location)
    private static let stride = 8
    private var starts = [0]

    init(advance: CGFloat, lineHeight: CGFloat) {
        self.advance = advance
        self.lineHeight = lineHeight
    }

    var size: CGSize {
        CGSize(width: ceil(widest) + 1, height: ceil(CGFloat(count) * lineHeight))
    }

    /// Returns false when TextKit needs to measure the whole output, e.g.
    /// for fallback fonts or a tab past the last configured stop.
    mutating func append(_ value: String) -> Bool {
        // Bridged JSON strings can be much slower to read a character at a time.
        let string = value as NSString
        var buffer = [unichar](repeating: 0, count: min(string.length, 16_384))
        var location = 0
        while location < string.length {
            let amount = min(buffer.count, string.length - location)
            string.getCharacters(&buffer, range: NSRange(location: location, length: amount))
            for unit in buffer[..<amount] {
                length += 1
                switch unit {
                case 0x0A where afterReturn:
                    // The line may have ended at the end of the last packet.
                    if (count - 1).isMultiple(of: Self.stride) { starts[starts.count - 1] = length }
                case 0x0A, 0x0D:
                    if count.isMultiple(of: Self.stride) { starts.append(length) }
                    count += 1
                    x = 0
                case 0x09:
                    guard let stop = Self.tabStops.first(where: { $0 > x }) else { return false }
                    x = stop
                case 0x20..<0x7F: x += advance
                default: return false
                }
                afterReturn = unit == 0x0D
                widest = max(widest, x)
            }
            location += amount
        }
        return true
    }

    /// Whole lines covering a dirty rectangle. Keep the original baseline
    /// when the first visible line has already scrolled partway out of view.
    func slice(_ rect: CGRect) -> (range: NSRange, origin: CGPoint)? {
        guard !rect.isEmpty, lineHeight > 0 else { return nil }
        let blockHeight = lineHeight * CGFloat(Self.stride)
        let first = max(0, Int(floor(rect.minY / blockHeight)))
        let end = Int(ceil(rect.maxY / blockHeight))
        guard first < end, first < starts.count else { return nil }
        let last = end < starts.count ? starts[end] : length
        let range = NSRange(location: starts[first], length: last - starts[first])
        return (range, CGPoint(x: 0, y: CGFloat(first) * blockHeight))
    }
}

/// Keep one native text view for selection, copying, keyboard navigation and
/// accessibility. For a large plain log, draw just the visible lines through
/// TextKit instead of laying out every preceding line after a scrollbar jump.
final class ToolLogTextView: NSTextView {
    var lines: ToolOutputLines?
    let outputFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    // NSTextView.font and the first character's attributes can refer to a
    // fallback font (e.g. emoji), which would change every subsequent line.
    var outputAttributes: [NSAttributedString.Key: Any] {
        [.font: outputFont, .foregroundColor: textColor ?? .textColor]
    }

    private var drawsSlice: Bool {
        guard let lines, lines.length >= 64 * 1024, lines.length == textStorage?.length else { return false }
        return selectedRange().length == 0
    }

    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        // NSTextView normally asks for glyphs all the way down to this rectangle
        // even before draw(_:) runs.
        super.setNeedsDisplay(rect, avoidAdditionalLayout: flag || drawsSlice)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard drawsSlice, let slice = lines?.slice(dirtyRect.intersection(bounds)), let textStorage else {
            super.draw(dirtyRect)
            return
        }
        let value = textStorage.mutableString.substring(with: slice.range)
        let visible = NSTextStorage(string: value, attributes: outputAttributes)
        let manager = NSLayoutManager()
        manager.backgroundLayoutEnabled = false
        let container = NSTextContainer(containerSize: CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                              height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        visible.addLayoutManager(manager)
        manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: container), at: slice.origin)
    }
}
