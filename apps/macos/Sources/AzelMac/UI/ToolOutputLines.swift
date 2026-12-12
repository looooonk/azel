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
    private var lineStart = 0
    private var needsMeasurement = false
    private var regular: Set<unichar> = []
    private let font: NSFont
    private(set) var length = 0
    private static let tabStops = NSParagraphStyle.default.tabStops.map(\.location)
    static let sliceThreshold = 64 * 1024
    private static let stride = 8
    private var starts = [0]

    init(advance: CGFloat, lineHeight: CGFloat, font: NSFont) {
        self.font = font
        self.advance = advance
        self.lineHeight = lineHeight
    }

    var size: CGSize {
        CGSize(width: ceil(max(widest, x)) + 1, height: ceil(CGFloat(count) * lineHeight))
    }

    /// Keep the fast count for regular glyphs. Batch unusual lines into a
    /// small TextKit document so a single emoji doesn't force full layout.
    mutating func update(from source: NSString) -> Bool {
        var exceptions: [NSRange] = []
        // If most of a log needs shaping, or the separate document would
        // become large itself, leave it to the original text view.
        var exceptionalLength = 0
        let budget = min(source.length / 4, 256 * 1024)
        // Bridged JSON strings can be much slower to read a character at a time.
        let end = source.length
        guard end >= length else { return false }
        var buffer = [unichar](repeating: 0, count: min(end - length, 16_384))
        while length < end {
            let amount = min(buffer.count, end - length)
            source.getCharacters(&buffer, range: NSRange(location: length, length: amount))
            var index = 0
            while index < amount {
                let start = index
                while index < amount, (0x20..<0x7F).contains(buffer[index]) { index += 1 }
                if index != start {
                    x += CGFloat(index - start) * advance
                    length += index - start
                    afterReturn = false
                    if index == amount { break }
                }
                let unit = buffer[index]
                index += 1
                length += 1
                switch unit {
                case 0x0A where afterReturn:
                    // The line may have ended at the end of the last packet.
                    lineStart = length
                    if (count - 1).isMultiple(of: Self.stride) { starts[starts.count - 1] = length }
                case 0x0A, 0x0D:
                    if needsMeasurement {
                        let range = NSRange(location: lineStart, length: length - 1 - lineStart)
                        exceptionalLength += range.length
                        guard exceptionalLength <= budget, exceptions.count < 4096 else { return false }
                        exceptions.append(range)
                        needsMeasurement = false
                    } else {
                        widest = max(widest, x)
                    }
                    lineStart = length
                    if count.isMultiple(of: Self.stride) { starts.append(length) }
                    count += 1
                    x = 0
                case 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                    return false
                case _ where needsMeasurement:
                    break
                case 0x09:
                    guard let stop = Self.tabStops.first(where: { $0 > x }) else { return false }
                    x = stop
                default:
                    if regular.contains(unit) {
                        x += advance
                    } else if isMonospaced(unit) {
                        regular.insert(unit)
                        x += advance
                    } else {
                        guard end >= Self.sliceThreshold else { return false }
                        needsMeasurement = true
                    }
                }
                afterReturn = unit == 0x0D
            }
        }
        if needsMeasurement {
            // Re-measure the final line after an append, including any part
            // of a grapheme cluster received in the previous packet.
            let range = NSRange(location: lineStart, length: length - lineStart)
            guard exceptionalLength + range.length <= budget else { return false }
            exceptions.append(range)
        }
        return exceptions.isEmpty || measure(exceptions, in: source)
    }

    private func isMonospaced(_ unit: unichar) -> Bool {
        // Restrict counting to independent letters, punctuation, operators
        // and box drawing characters covered by the original font.
        switch unit {
        case 0xA1...0xAC, 0xAE...0x2AF, 0x370...0x481, 0x48A...0x52F, 0x2010...0x2027,
             0x2030...0x205E, 0x2190...0x22FF, 0x2500...0x25FF, 0x2713:
            var character = unit
            var glyph: CGGlyph = 0
            return CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
                && CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1) == advance
        default:
            return false
        }
    }

    private mutating func measure(_ ranges: [NSRange], in source: NSString) -> Bool {
        let value = ranges.map { source.substring(with: $0) }.joined(separator: "\n")
        let layout = ToolLogLayout(value, attributes: [.font: font])
        var widths: [CGFloat] = []
        let height = lineHeight
        layout.manager.enumerateLineFragments(forGlyphRange: layout.glyphs) { _, used, _, _, stop in
            // Different line heights or extra line breaks require native layout.
            guard used.height == height else { stop.pointee = true; return }
            widths.append(used.maxX)
        }
        guard widths.count == ranges.count else { return false }
        if needsMeasurement { x = widths.removeLast() }
        widest = max(widest, widths.max() ?? 0)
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
        guard let lines, lines.length >= ToolOutputLines.sliceThreshold, lines.length == textStorage?.length else { return false }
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
        let layout = ToolLogLayout(value, attributes: outputAttributes)
        layout.manager.drawGlyphs(forGlyphRange: layout.glyphs, at: slice.origin)
    }
}

/// The sparse measurements and the visible slice must use the same native
/// layout settings as the text view that handles selecting and copying.
private struct ToolLogLayout {
    let manager = NSLayoutManager()
    let storage: NSTextStorage
    let glyphs: NSRange

    init(_ value: String, attributes: [NSAttributedString.Key: Any]) {
        storage = NSTextStorage(string: value, attributes: attributes)
        manager.backgroundLayoutEnabled = false
        let container = NSTextContainer(containerSize: CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                              height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        glyphs = manager.glyphRange(for: container)
    }
}
