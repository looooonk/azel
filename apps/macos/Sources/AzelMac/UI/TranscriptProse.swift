import Markdown
import MarkdownView
import SwiftMath
import SwiftUI

/// One native text layout per paragraph lets words after a formula or link use
/// the remainder of its line. Each typeset formula occupies one baseline-aligned glyph.
struct TranscriptProse: Equatable {
    let cwd: String
    let size: CGFloat
    let math: MarkdownMathContext?
    let blockSpacing: CGFloat
    var collapsedRequest = false
    var fromStart = false
    var lastVisibleLine: Int?

    // Even at the smallest text size, 32 list markers, table rows or the
    // gaps between 32 blocks extend past the 220-point collapsed bubble.
    static let previewRows = 32
    private static let placeholder = #/markdownview-math\(inline:([0-9a-fA-F-]{36})\)/#

    struct Span: Equatable {
        var text: String
        var glyph: FormulaGlyph?
        var link: URL?
        var traits: NSFontTraitMask = []
        var code = false
        var struck = false
        var fileIcon = false
    }

    @ViewBuilder func text(_ node: any Markup, size override: CGFloat? = nil, bold: Bool = false,
                           alignment: NSTextAlignment = .left, leading: CGFloat, ascent: CGFloat) -> some View {
        let size = override ?? self.size
        let spans = spans(node, style: Span(text: "", traits: bold ? .boldFontMask : []), size: size)
        let text = TranscriptLinkedText(spans: spans, size: size, alignment: alignment, leading: leading)
        if let lastVisibleLine, let first = node.range?.lowerBound.line, first > lastVisibleLine {
            HiddenRequestParagraph(text: text).alignmentGuide(.firstTextBaseline) { _ in ascent }
        } else {
            text.alignmentGuide(.firstTextBaseline) { _ in ascent }
        }
    }

    private func spans(_ node: any Markup, style: Span, size: CGFloat) -> [Span] {
        var style = style
        func literal(_ text: String) -> Span { var span = style; span.text = text; return span }
        switch node {
        case let node as Markdown.Text:
            let source = node.string
            guard let math, !math.inlineMathStorage.isEmpty else { return [literal(source)] }
            var result: [Span] = []
            var cursor = source.startIndex
            for match in source.matches(of: Self.placeholder) {
                guard let id = UUID(uuidString: String(match.1)), let latex = math.inlineMathStorage[id] else { continue }
                if cursor < match.range.lowerBound { result.append(literal(String(source[cursor..<match.range.lowerBound]))) }
                let count = latex.hasPrefix("$") ? 1 : 2
                let formula = String(latex.dropFirst(count).dropLast(count))
                var equation = literal(formula)
                equation.glyph = FormulaGlyph.render(formula, size: size)
                result.append(equation)
                cursor = match.range.upperBound
            }
            if cursor < source.endIndex { result.append(literal(String(source[cursor...]))) }
            return result
        case is SoftBreak: return [literal(" ")]
        case is LineBreak: return [literal("\n")]
        case let code as InlineCode:
            style.code = true
            return [literal(code.code)]
        case let link as Markdown.Link:
            if let raw = link.destination {
                style.link = TranscriptAsset.linkURL(raw, cwd: cwd)
            }
        case is Strong: style.traits.insert(.boldFontMask)
        case is Emphasis: style.traits.insert(.italicFontMask)
        case is Strikethrough: style.struck = true
        case let html as InlineHTML: return [literal(html.rawHTML)]
        default: break
        }
        var children: [Span] = []
        var breaks = 0
        for child in node.children {
            if collapsedRequest, child is LineBreak {
                breaks += 1
                if breaks == Self.previewRows { break }
            }
            children += spans(child, style: style, size: size)
        }
        if node is Markdown.Link, style.link?.isFileURL == true {
            var icon = literal(" ")
            icon.fileIcon = true
            children.insert(icon, at: 0)
        }
        return children
    }
}

final class FormulaGlyph: NSObject {
    let image: NSImage
    let descent: CGFloat

    private init(image: NSImage, descent: CGFloat) { self.image = image; self.descent = descent }

    private static let cache: NSCache<NSString, FormulaGlyph> = {
        let cache = NSCache<NSString, FormulaGlyph>()
        cache.countLimit = 512
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    // SwiftMath reads TeX's optional row skip as the first cell of the
    // next row. Use its normal table spacing, keeping bracketed math intact.
    private static let rowSkip = #/\\\\\*?[ \t]*\[[ \t]*[+-]?(?:\d+(?:\.\d*)?|\.\d+)[ \t]*(?:pt|em|ex|mu|mm|cm|in|bp|pc|dd|cc|sp)[ \t]*\]/#

    static func typesettingSource(_ formula: String) -> String {
        var source = formula
        if source.containsBytes("\\\\") {
            source = source.replacing(rowSkip, with: #"\\"#)
        }
        // A plain centered array has the same layout as an unbracketed
        // matrix. Leave custom column specifications for the text fallback.
        if source.containsBytes("\\begin{array}") {
            source = source.replacing(#/\\begin\{array\}\s*\{(?:\s*c)+\s*\}/#, with: #"\begin{matrix}"#)
                .replacingOccurrences(of: #"\end{array}"#, with: #"\end{matrix}"#)
        }
        return source
    }

    static func render(_ formula: String, size: CGFloat, mode: MTMathUILabelMode = .text) -> FormulaGlyph? {
        let key = "\(mode)|\(size)|\(formula)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        var renderer = MathImage(latex: typesettingSource(formula), fontSize: size, textColor: .black, labelMode: mode)
        let (_, image, metrics) = renderer.asImage()
        guard let image, let metrics, image.size.width > 0, image.size.height > 0 else { return nil }
        image.isTemplate = true
        image.accessibilityDescription = formula
        let glyph = FormulaGlyph(image: image, descent: metrics.descent)
        let cost = image.representations.reduce(0) { $0 + max(0, $1.pixelsWide) * max(0, $1.pixelsHigh) * 4 }
        cache.setObject(glyph, forKey: key, cost: cost)
        return glyph
    }
}
