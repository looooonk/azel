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

    func visitCodeBlock(_ block: CodeBlock) { code(block, background: .backgroundColor) }
    func visitInlineCode(_ inline: InlineCode) { code(inline, background: .inlineCodeBackground) }

    private func code(_ node: any Markup, background: NSAttributedString.Key) {
        guard let range = range(node) else { return }
        storage.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular),
                               background: ink.withAlphaComponent(0.09)], range: range)
    }

    mutating func visitListItem(_ item: ListItem) {
        if let itemRange = range(item), let content = item.child(at: 0), let body = range(content),
           body.location > itemRange.location {
            let marker = NSRange(location: itemRange.location, length: body.location - itemRange.location)
            let paragraph = NSMutableParagraphStyle()
            let prefix = (storage.string as NSString).substring(with: marker) as NSString
            paragraph.headIndent = ceil(prefix.size(withAttributes: [.font: font]).width)
            if item.parent is UnorderedList, let first = (prefix as String).first, "-+*".contains(first) {
                var bullet: UniChar = 0x2022
                var glyph = CGGlyph()
                if CTFontGetGlyphsForCharacters(font, &bullet, &glyph, 1),
                   let info = NSGlyphInfo(cgGlyph: glyph, for: font, baseString: String(first)) {
                    storage.addAttribute(.glyphInfo, value: info, range: NSRange(location: marker.location, length: 1))
                }
            }
            storage.addAttribute(.paragraphStyle, value: paragraph, range: itemRange)
            storage.addAttribute(.foregroundColor, value: ink.withAlphaComponent(0.65), range: marker)
        }
        descendInto(item)
    }
}
