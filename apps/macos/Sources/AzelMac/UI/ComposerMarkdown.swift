import AppKit
import Markdown

/// Style the draft in place so selection, undo, paste, and the outgoing message
/// all continue to use the author's original Markdown.
struct ComposerMarkdown: MarkupWalker {
    let storage: NSTextStorage
    let font: NSFont
    let ink: NSColor
    private let source: String
    private let region: NSRange
    private let lineStarts: [Int]
    private let utf16Offsets: [Int]
    private lazy var codeFace = Self.codeFont(for: font)
    private lazy var codeBackground = ink.withAlphaComponent(0.09)
    private lazy var markerInk = ink.withAlphaComponent(0.65)
    private var lastMarker: (lead: String, prefix: String, bullet: NSGlyphInfo?, width: CGFloat)?
    private var listDepth = 0
    private var traits: NSFontTraitMask = []
    private var fonts: [NSFontTraitMask.RawValue: NSFont] = [:]

    init(storage: NSTextStorage, font: NSFont, ink: NSColor, startingAt start: Int = 0) {
        self.storage = storage
        self.font = font
        self.ink = ink
        region = NSRange(location: start, length: storage.length - start)
        let source = storage.draftSource(startingAt: start)
        self.source = source
        // A single line beginning with a letter cannot start a list or
        // indented code. Only emphasis and inline code could change its style.
        if source.first?.isLetter == true, !source.utf8.contains(where: {
            $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "`")
                || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r")
        }) {
            lineStarts = []
            utf16Offsets = []
            return
        }

        // CommonMark measures columns in UTF-8 bytes. AppKit styles UTF-16
        // ranges. ASCII needs no conversion table.
        var starts = [0]
        var afterReturn = false
        for (index, byte) in source.utf8.enumerated() {
            if byte == 10 && afterReturn { starts[starts.count - 1] = index + 1 }
            else if byte == 10 || byte == 13 { starts.append(index + 1) }
            afterReturn = byte == 13
        }
        lineStarts = starts
        if source.utf8.count == region.length {
            utf16Offsets = []
        } else {
            var offsets: [Int] = []
            offsets.reserveCapacity(source.utf8.count + 1)
            var utf16 = 0
            for scalar in source.unicodeScalars {
                for _ in 0..<scalar.utf8.count { offsets.append(utf16) }
                utf16 += scalar.utf16.count
            }
            offsets.append(utf16)
            utf16Offsets = offsets
        }
    }

    var plainLine: Bool { lineStarts.isEmpty && region.location == 0 }

    /// Earlier list rows share the last item's marker column. Reuse it
    /// only if the parser still sees the same final list and marker.
    struct ListTail {
        let marker: NSRange
        let column: CGFloat
    }

    private(set) var listTail: ListTail?

    mutating func apply(preservingPlainPrefix prefix: Int = 0) {
        storage.beginEditing()
        defer { storage.endEditing() }
        if lineStarts.isEmpty {
            reset(from: region.location == 0 ? prefix : region.location)
            return
        }

        let document = Document(parsing: source)
        reset(from: region.location)
        visit(document)
    }

    private func reset(from start: Int) {
        storage.setAttributes([.font: font, .foregroundColor: ink], range: NSRange(location: start, length: storage.length - start))
    }

    /// The marker begins a top-level item and was untouched by the edit.
    /// Parse just that item. A new sibling, a changed marker width or a
    /// different block structure requires measuring the whole list again.
    mutating func styleLastItem(_ tail: ListTail) -> Bool {
        let document = Document(parsing: source)
        guard document.childCount == 1, let list = document.child(at: 0) as? any ListItemContainer,
              list.childCount == 1, let item = list.child(at: 0) as? ListItem,
              range(item)?.location == tail.marker.location,
              let paragraph = item.child(at: 0) as? Paragraph, range(paragraph)?.location == NSMaxRange(tail.marker) else {
            return false
        }

        storage.beginEditing()
        defer { storage.endEditing() }
        reset(from: tail.marker.location)
        guard let marker = styleMarker(of: item) else { return false }
        align(marker, paragraph: indented(by: tail.column))
        visit(item)
        return true
    }

    private func range(_ node: any Markup) -> NSRange? {
        guard let range = node.range else { return nil }
        func offset(_ point: SourceLocation) -> Int? {
            guard lineStarts.indices.contains(point.line - 1) else { return nil }
            let byte = lineStarts[point.line - 1] + point.column - 1
            if utf16Offsets.isEmpty { return (0...region.length).contains(byte) ? byte : nil }
            return utf16Offsets.indices.contains(byte) ? utf16Offsets[byte] : nil
        }
        guard let start = offset(range.lowerBound), let end = offset(range.upperBound), end >= start else { return nil }
        return NSRange(location: region.location + start, length: end - start)
    }

    mutating func visitStrong(_ strong: Strong) { emphasis(strong, trait: .boldFontMask) }
    mutating func visitEmphasis(_ emphasis: Emphasis) { self.emphasis(emphasis, trait: .italicFontMask) }

    private mutating func emphasis(_ node: any Markup, trait: NSFontTraitMask) {
        let previous = traits
        traits.insert(trait)
        if let range = range(node) {
            let face = fonts[traits.rawValue] ?? NSFontManager.shared.convert(font, toHaveTrait: traits)
            fonts[traits.rawValue] = face
            storage.addAttribute(.font, value: face, range: range)
        }
        descendInto(node)
        traits = previous
    }

    mutating func visitCodeBlock(_ block: CodeBlock) {
        guard var range = range(block) else { return }
        // An open fence runs to the end of the draft, past the line break the parser can leave out of it,
        // so a line typed after it starts in the code font.
        if isOpenFence(block, at: range) { range.length = storage.length - range.location }
        code(range, background: .codeBlockBackground)
    }

    mutating func visitInlineCode(_ inline: InlineCode) {
        if let range = range(inline) { code(range, background: .inlineCodeBackground) }
    }

    private static func codeFont(for font: NSFont) -> NSFont {
        .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
    }

    private mutating func code(_ range: NSRange, background: NSAttributedString.Key) {
        storage.addAttributes([.font: codeFace, background: codeBackground], range: range)
    }

    /// Whether `block`, at `range` of the draft, is a fence the draft never closes. Past its first line, such a
    /// block's source is its code. A closed fence's source also holds the closing fence, and an indented
    /// block's code includes its first line.
    private func isOpenFence(_ block: CodeBlock, at range: NSRange) -> Bool {
        var source = (storage.string as NSString).substring(with: range)
        if source.utf8.contains(13) {
            source = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        guard let fenceEnd = source.firstIndex(of: "\n") else { return block.code.isEmpty }
        return source[fenceEnd...].trimmingCharacters(in: .newlines) == block.code.trimmingCharacters(in: .newlines)
    }

    /// The attributes of text typed at `location`, in the code font where it continues a code block. The empty
    /// last line of an open block takes its height from them, so the line keeps its height once typed on.
    func typingAttributes(at location: Int) -> [NSAttributedString.Key: Any] {
        Self.typingAttributes(in: storage, at: location, font: font, ink: ink)
    }

    static func typingAttributes(in storage: NSTextStorage, at location: Int, font: NSFont, ink: NSColor)
        -> [NSAttributedString.Key: Any] {
        let inBlock = location > 0 && location <= storage.length
            && storage.attribute(.codeBlockBackground, at: location - 1, effectiveRange: nil) != nil
        return [.font: inBlock ? codeFont(for: font) : font, .foregroundColor: ink]
    }

    mutating func visitOrderedList(_ list: OrderedList) {
        alignItems(of: list)
        descendInto(list)
    }

    mutating func visitUnorderedList(_ list: UnorderedList) {
        alignItems(of: list)
        descendInto(list)
    }

    mutating func visitListItem(_ item: ListItem) {
        listDepth += 1
        descendInto(item)
        listDepth -= 1
    }

    /// Starts the text of each item in `list`, and its wrapped lines, at the column past the widest marker.
    /// Numbers differ in width in most fonts, so kerning pads the space after each narrower marker.
    private mutating func alignItems(of list: some ListItemContainer) {
        var markers: [ItemMarker] = []
        markers.reserveCapacity(list.childCount)
        for item in list.listItems {
            if let marker = styleMarker(of: item) { markers.append(marker) }
        }
        guard let widest = markers.lazy.map(\.width).max() else { return }
        let column = ceil(widest)
        let paragraph = indented(by: column)
        for marker in markers { align(marker, paragraph: paragraph) }
        if let parent = list.parent as? Document, list.indexInParent == parent.childCount - 1,
           let last = markers.last, last.lines.location == last.range.location,
           list.childCount == markers.count, let item = list.child(at: list.childCount - 1) as? ListItem,
           item.child(at: 0) is Paragraph {
            listTail = ListTail(marker: last.range, column: column)
        }
    }

    private func indented(by column: CGFloat) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        // The source spaces are already in the marker width. Shift both the
        // marker and its wrapped text by one extra em per enclosing item.
        paragraph.firstLineHeadIndent = CGFloat(listDepth) * font.pointSize
        paragraph.headIndent = paragraph.firstLineHeadIndent + column
        return paragraph
    }

    private func align(_ marker: ItemMarker, paragraph: NSParagraphStyle) {
        storage.addAttribute(.paragraphStyle, value: paragraph, range: marker.lines)
        let column = paragraph.headIndent - paragraph.firstLineHeadIndent
        storage.addAttribute(.kern, value: column - marker.width,
                             range: NSRange(location: NSMaxRange(marker.range) - 1, length: 1))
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
    private mutating func styleMarker(of item: ListItem) -> ItemMarker? {
        guard let itemRange = range(item) else { return nil }
        let text = storage.mutableString
        // An empty item is only its marker.
        let end = item.child(at: 0).flatMap(range)?.location ?? NSMaxRange(itemRange)
        guard end > itemRange.location else { return nil }
        let marker = NSRange(location: itemRange.location, length: end - itemRange.location)
        let prefix = text.substring(with: marker)
        guard let last = prefix.last, last == " " || last == "\t", !prefix.contains(where: \.isNewline) else { return nil }
        // The paragraph starts before any indentation. Adjacent bullets
        // usually share the same raw prefix, glyph and measured width.
        let lineStart = text.lineRange(for: NSRange(location: marker.location, length: 0)).location
        let lead = text.substring(with: NSRange(location: lineStart, length: marker.location - lineStart))
        let width: CGFloat
        let bullet: NSGlyphInfo?
        if let saved = lastMarker, saved.lead == lead, saved.prefix == prefix {
            bullet = saved.bullet
            width = saved.width
        } else {
            var rendered = prefix
            var point: UniChar = 0x2022
            var glyph = CGGlyph()
            if item.parent is UnorderedList, let first = prefix.first, "-+*".contains(first),
               CTFontGetGlyphsForCharacters(font, &point, &glyph, 1),
               let info = NSGlyphInfo(cgGlyph: glyph, for: font, baseString: String(first)) {
                bullet = info
                rendered = "\u{2022}" + prefix.dropFirst()
            } else { bullet = nil }
            width = ((lead + rendered) as NSString).size(withAttributes: [.font: font]).width
            lastMarker = (lead, prefix, bullet, width)
        }
        if let bullet {
            storage.addAttribute(.glyphInfo, value: bullet, range: NSRange(location: marker.location, length: 1))
        }
        storage.addAttribute(.foregroundColor, value: markerInk, range: marker)
        return ItemMarker(range: marker, lines: NSRange(location: lineStart, length: NSMaxRange(itemRange) - lineStart),
                          width: width)
    }
}
