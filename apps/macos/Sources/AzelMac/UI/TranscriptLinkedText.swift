import AppKit
import SwiftUI

/// TextKit keeps the link's hit region, selectable text, and equation attachments
/// in the same line layout, including after a panel changes the available width.
struct TranscriptLinkedText: NSViewRepresentable {
    let spans: [TranscriptProse.Span]
    let size: CGFloat
    let alignment: NSTextAlignment
    let leading: CGFloat
    @EnvironmentObject private var prefs: DesktopPreferences
    @Environment(\.openURL) private var openURL

    final class Coordinator: NSObject, NSTextViewDelegate {
        var open: ((URL) -> Void)?
        var lastStyle: Style?
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            open?(url)
            return true
        }
    }

    struct Style: Equatable {
        let spans: [TranscriptProse.Span]
        let font: NSFont
        let ink: NSColor
        let accent: NSColor
        let alignment: NSTextAlignment
        let leading: CGFloat
    }

    final class LinkView: NSTextView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let text = LinkView(usingTextLayoutManager: false)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = false
        text.minSize = .zero
        text.maxSize = CGSize(width: 1_000_000, height: 1_000_000)
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        text.delegate = context.coordinator
        return text
    }

    func updateNSView(_ text: NSTextView, context: Context) {
        context.coordinator.open = { openURL($0) }
        let palette = context.environment.themePalette
        let style = Style(spans: spans, font: prefs.conversationTypeface.appKitFont(size: size),
                          ink: palette.ink.nsColor, accent: palette.accent.nsColor, alignment: alignment, leading: leading)
        guard context.coordinator.lastStyle != style else { return }
        context.coordinator.lastStyle = style
        text.linkTextAttributes = [.foregroundColor: style.accent, .underlineStyle: NSUnderlineStyle.single.rawValue]
        let content = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineSpacing = leading
        for span in spans {
            let base = span.code ? NSFont.monospacedSystemFont(ofSize: size * 0.93, weight: .regular) : style.font
            let font = span.traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: span.traits)
            let color = span.link == nil ? style.ink : style.accent
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            if let url = span.link { attributes[.link] = url }
            if span.struck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if span.code { attributes[.backgroundColor] = style.ink.withAlphaComponent(0.1) }

            if let glyph = span.glyph {
                content.append(attachment(glyph.image, size: glyph.image.size, descent: glyph.descent,
                                          color: color, attributes: attributes))
            } else {
                if span.fileIcon, let icon = NSImage(systemSymbolName: "doc", accessibilityDescription: "File") {
                    let height = size * 0.8
                    let dimensions = CGSize(width: height * icon.size.width / icon.size.height, height: height)
                    content.append(attachment(icon, size: dimensions, descent: 0, color: color, attributes: attributes))
                }
                content.append(NSAttributedString(string: span.text, attributes: attributes))
            }
        }
        text.textStorage?.setAttributedString(content)
    }

    private func attachment(_ image: NSImage, size: CGSize, descent: CGFloat, color: NSColor,
                            attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: -descent), size: size)
        let run = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
        run.addAttributes(attributes, range: NSRange(location: 0, length: run.length))
        return run
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let storage = nsView.textStorage else { return nil }
        let width = min(1_000_000, max(1, proposal.width ?? 1_000_000))
        let rect = storage.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: min(width, ceil(rect.width)), height: ceil(rect.height))
    }
}
