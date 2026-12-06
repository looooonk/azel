import Markdown
import MarkdownView
import SwiftMath
import SwiftUI

/// One native text layout per paragraph lets words after a formula or link use
/// the remainder of its line. Each typeset formula occupies one baseline-aligned glyph.
struct TranscriptProse {
    let cwd: String
    let size: CGFloat
    let math: MarkdownMathContext?
    let blockSpacing: CGFloat
    private static let placeholder = #/markdownview-math\(inline:([0-9a-fA-F-]{36})\)/#

    struct Span: Equatable {
        var text: String
        var glyph: FormulaGlyph?
        var link: URL?
        var traits: NSFontTraitMask = []
        var code = false
        var struck = false
        var fileIcon = false

        func label(size: CGFloat) -> SwiftUI.Text {
            var label = SwiftUI.Text(verbatim: text)
            if let glyph {
                label = SwiftUI.Text(Image(nsImage: glyph.image)).baselineOffset(-glyph.descent)
            } else if code {
                var attributed = AttributedString(text)
                attributed.font = .system(size: size * 0.93, design: .monospaced)
                attributed.backgroundColor = PanelColor.ink.opacity(0.1)
                label = SwiftUI.Text(attributed)
            }
            if traits.contains(.boldFontMask) { label = label.bold() }
            if traits.contains(.italicFontMask) { label = label.italic() }
            return label.strikethrough(struck)
        }
    }

    @ViewBuilder func text(_ node: any Markup, size override: CGFloat? = nil, bold: Bool = false,
                           alignment: NSTextAlignment = .left, leading: CGFloat, ascent: CGFloat) -> some View {
        let size = override ?? self.size
        let spans = spans(node, style: Span(text: "", traits: bold ? .boldFontMask : []), size: size)
        if spans.contains(where: { $0.link != nil }) {
            TranscriptLinkedText(spans: spans, size: size, alignment: alignment, leading: leading)
                .alignmentGuide(.firstTextBaseline) { _ in ascent }
        } else {
            spans.reduce(SwiftUI.Text("")) { $0 + $1.label(size: size) }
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
                style.link = URL(string: raw, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true))?.absoluteURL
            }
        case is Strong: style.traits.insert(.boldFontMask)
        case is Emphasis: style.traits.insert(.italicFontMask)
        case is Strikethrough: style.struck = true
        case let html as InlineHTML: return [literal(html.rawHTML)]
        default: break
        }
        var children = node.children.flatMap { spans($0, style: style, size: size) }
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

    static func render(_ formula: String, size: CGFloat, mode: MTMathUILabelMode = .text) -> FormulaGlyph? {
        let key = "\(mode)|\(size)|\(formula)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        var renderer = MathImage(latex: formula, fontSize: size, textColor: .black, labelMode: mode)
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
