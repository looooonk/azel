import AppKit
import Markdown

/// Style the draft in place so selection, undo, paste, and the outgoing message
/// all continue to use the author's original Markdown.
struct ComposerMarkdown: MarkupWalker {
    let storage: NSTextStorage
    let font: NSFont
    let ink: NSColor
    private let lineStarts: [Int]
    private let utf16Offsets: [Int]
    private var traits: NSFontTraitMask = []

    init(storage: NSTextStorage, font: NSFont, ink: NSColor) {
        self.storage = storage
        self.font = font
        self.ink = ink
        // CommonMark measures columns in UTF-8 bytes. AppKit styles UTF-16 ranges.
        var starts = [0], offsets = [0], utf16 = 0
        for scalar in storage.string.unicodeScalars {
            offsets.append(contentsOf: repeatElement(utf16, count: scalar.utf8.count - 1))
            utf16 += scalar.utf16.count
            offsets.append(utf16)
            if scalar == "\n" { starts.append(offsets.count - 1) }
        }
        lineStarts = starts
        utf16Offsets = offsets
    }

    mutating func apply() {
        let document = Document(parsing: storage.string)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: ink], range: NSRange(location: 0, length: storage.length))
        visit(document)
        storage.endEditing()
    }

    private func range(_ node: any Markup) -> NSRange? {
        guard let range = node.range else { return nil }
        func offset(_ point: SourceLocation) -> Int? {
            guard lineStarts.indices.contains(point.line - 1) else { return nil }
            let byte = lineStarts[point.line - 1] + point.column - 1
            return utf16Offsets.indices.contains(byte) ? utf16Offsets[byte] : nil
        }
        guard let start = offset(range.lowerBound), let end = offset(range.upperBound), end >= start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    mutating func visitStrong(_ strong: Strong) { emphasis(strong, trait: .boldFontMask) }
    mutating func visitEmphasis(_ emphasis: Emphasis) { self.emphasis(emphasis, trait: .italicFontMask) }

    private mutating func emphasis(_ node: any Markup, trait: NSFontTraitMask) {
        let previous = traits
        traits.insert(trait)
        if let range = range(node) {
            storage.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: traits), range: range)
        }
        descendInto(node)
        traits = previous
    }

    func visitCodeBlock(_ block: CodeBlock) {
        guard var range = range(block) else { return }
        // An open fence runs to the end of the draft, past the line break the parser can leave out of it,
        // so a line typed after it starts in the code font.
        if isOpenFence(block, at: range) { range.length = storage.length - range.location }
        code(range, background: .backgroundColor)
    }

    func visitInlineCode(_ inline: InlineCode) {
        if let range = range(inline) { code(range, background: .inlineCodeBackground) }
    }

    private var codeFont: NSFont { .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular) }

    private func code(_ range: NSRange, background: NSAttributedString.Key) {
        storage.addAttributes([.font: codeFont, background: ink.withAlphaComponent(0.09)], range: range)
    }

    /// Whether `block`, at `range` of the draft, is a fence the draft never closes. Past its first line, such a
    /// block's source is its code. A closed fence's source also holds the closing fence, and an indented
    /// block's code includes its first line.
    private func isOpenFence(_ block: CodeBlock, at range: NSRange) -> Bool {
        let source = (storage.string as NSString).substring(with: range)
        guard let fenceEnd = source.firstIndex(of: "\n") else { return block.code.isEmpty }
        return source[fenceEnd...].trimmingCharacters(in: .newlines) == block.code.trimmingCharacters(in: .newlines)
    }

    /// The attributes of text typed at `location`, in the code font where it continues a code block. The empty
    /// last line of an open block takes its height from them, so the line keeps its height once typed on.
    func typingAttributes(at location: Int) -> [NSAttributedString.Key: Any] {
        let inBlock = location > 0 && location <= storage.length
            && storage.attribute(.backgroundColor, at: location - 1, effectiveRange: nil) != nil
        return [.font: inBlock ? codeFont : font, .foregroundColor: ink]
    }

    mutating func visitOrderedList(_ list: OrderedList) {
        alignItems(of: list)
        descendInto(list)
    }

    mutating func visitUnorderedList(_ list: UnorderedList) {
        alignItems(of: list)
        descendInto(list)
    }

    /// Starts the text of each item in `list`, and its wrapped lines, at the column past the widest marker.
    /// Numbers differ in width in most fonts, so kerning pads the space after each narrower marker.
    private func alignItems(of list: some ListItemContainer) {
        let markers = list.listItems.compactMap(styleMarker)
        guard let widest = markers.map(\.width).max() else { return }
        let column = ceil(widest)
        for marker in markers {
            let paragraph = NSMutableParagraphStyle()
            paragraph.headIndent = column
            storage.addAttribute(.paragraphStyle, value: paragraph, range: marker.lines)
            storage.addAttribute(.kern, value: column - marker.width,
                                 range: NSRange(location: NSMaxRange(marker.range) - 1, length: 1))
        }
    }

    private struct ItemMarker {
        /// The marker and the space after it.
        let range: NSRange
        /// The item from the start of its marker's line, so nested items wrap past the indent before their marker.
        let lines: NSRange
        /// The width from the start of the marker's line to the item's text.
        let width: CGFloat
    }

    /// Dims `item`'s marker and draws a `-`, `+`, or `*` as a bullet.
    /// - Returns: Where the marker is, or nil if the item's text does not start on the marker's line.
    private func styleMarker(of item: ListItem) -> ItemMarker? {
        guard let itemRange = range(item) else { return nil }
        let text = storage.string as NSString
        // An empty item is only its marker.
        let end = item.child(at: 0).flatMap(range)?.location ?? NSMaxRange(itemRange)
        guard end > itemRange.location else { return nil }
        let marker = NSRange(location: itemRange.location, length: end - itemRange.location)
        var prefix = text.substring(with: marker)
        guard let last = prefix.last, last == " " || last == "\t", !prefix.contains("\n") else { return nil }
        if item.parent is UnorderedList, let first = prefix.first, "-+*".contains(first) {
            var bullet: UniChar = 0x2022
            var glyph = CGGlyph()
            if CTFontGetGlyphsForCharacters(font, &bullet, &glyph, 1),
               let info = NSGlyphInfo(cgGlyph: glyph, for: font, baseString: String(first)) {
                storage.addAttribute(.glyphInfo, value: info, range: NSRange(location: marker.location, length: 1))
                prefix = "\u{2022}" + prefix.dropFirst()
            }
        }
        storage.addAttribute(.foregroundColor, value: ink.withAlphaComponent(0.65), range: marker)
        // A line takes the paragraph style of its first character, so the style starts with the line.
        let lineStart = text.lineRange(for: NSRange(location: itemRange.location, length: 0)).location
        let lead = text.substring(with: NSRange(location: lineStart, length: itemRange.location - lineStart))
        return ItemMarker(range: marker, lines: NSRange(location: lineStart, length: NSMaxRange(itemRange) - lineStart),
                          width: ((lead + prefix) as NSString).size(withAttributes: [.font: font]).width)
    }
}
