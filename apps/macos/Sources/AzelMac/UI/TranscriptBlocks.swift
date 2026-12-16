import Markdown
import MarkdownView
import SwiftUI

struct TranscriptBlocks: View, Equatable {
    let result: MarkdownParseResult
    let node: any Markup
    let prose: TranscriptProse
    /// The message segment a root document renders, which keeps its reading anchors distinct.
    var segment = 0

    @Environment(\.transcriptMessageID) private var messageID

    /// A new packet reparses its segment, but usually only changes the
    /// last block. Compare the parsed values, including link destinations
    /// and formatting, because later reference definitions can change them.
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.segment == rhs.segment, lhs.prose == rhs.prose else { return false }
        // A preview also depends on source lines. Identical Markdown
        // structures can have different line numbers after a blank line.
        if lhs.prose.lastVisibleLine != nil { return lhs.node.isIdentical(to: rhs.node) }
        return lhs.node.hasSameStructure(as: rhs.node)
    }

    private func visible<Rows: Sequence>(_ rows: Rows) -> [(offset: Int, element: Rows.Element)] {
        if prose.collapsedRequest { return Array(rows.prefix(TranscriptProse.previewRows).enumerated()) }
        return Array(rows.enumerated())
    }

    var body: some View {
        switch node {
        case is Markdown.Document:
            let children = visible(node.children)
            blockStack(count: children.count, spacing: prose.blockSpacing) { range in
                ForEach(0..<range.count, id: \.self) { local in
                    let (index, child) = children[range.lowerBound + local]
                    block(child).selectionPart(index)
                        .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, anchor in
                            guard let messageID else { return }
                            let id = TranscriptReadingID(message: messageID, segment: segment, block: index)
                            anchors[id] = .init(bounds: anchor)
                        }
                }
            }
        case is ListItem:
            VStack(alignment: .leading, spacing: 0) {
                ForEach(visible(node.children), id: \.offset) { index, child in
                    let nested = child is OrderedList || child is UnorderedList
                    block(child).selectionPart(index)
                        .padding(.top, index == 0 ? 0 : (nested ? listGap : prose.blockSpacing))
                }
            }
        case let list as UnorderedList: listRows(visible(list.listItems), start: nil)
        case let list as OrderedList: listRows(visible(list.listItems), start: Int(list.startIndex))
        case is BlockQuote:
            HStack(spacing: 9) {
                Rectangle().fill(PanelColor.secondaryInk).frame(width: 2)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(visible(node.children), id: \.offset) { index, child in block(child).selectionPart(index) }
                }
            }
        case let table as Markdown.Table:
            tableView(table).id(blockID)
        case let p as Paragraph:
            formatted(p)
        case let h as Heading:
            formatted(h, size: headingSize(h.level), bold: true)
                .font(prefs.conversationTypeface.font(size: headingSize(h.level), weight: .bold)).accessibilityAddTraits(.isHeader)
        default:
            // Keep the existing interactive image galleries, code blocks, display math
            // and standalone file links in the MarkdownView renderer.
            if let child = node as? any BlockMarkup { standardBlock(child) }
        }
    }

    // Horizontally scrolled tables and interactive galleries keep their own
    // state. Reset it when a recycled row moves within the same message.
    private struct BlockID: Hashable {
        let message: String?
        let path: IndexPath
    }

    @Environment(\.selectionPath) private var path
    private var blockID: BlockID { .init(message: messageID, path: path) }

    @Environment(DesktopPreferences.self) private var prefs

    @ViewBuilder private func formatted(_ node: any InlineContainer, size: CGFloat? = nil,
                                        bold: Bool = false, alignment: NSTextAlignment = .left) -> some View {
        if let parts = TranscriptDisplayMath.parts(of: node, math: result.mathContext) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(visible(parts), id: \.offset) { index, part in
                    Group {
                        switch part {
                        case .prose(let p): inlineBody(p, size: size, bold: bold, alignment: alignment)
                        case .equation(let latex): TranscriptEquation(equation: latex, size: (size ?? prose.size) * 1.1)
                        }
                    }.selectionPart(index)
                }
            }
        } else { inlineBody(node, size: size, bold: bold, alignment: alignment) }
    }

    @ViewBuilder private func inlineBody(_ node: any InlineContainer, size: CGFloat?,
                                         bold: Bool, alignment: NSTextAlignment) -> some View {
        let font = prefs.conversationTypeface.appKitFont(size: size ?? prose.size)
        // Share the same baseline distance across SwiftUI text, TextKit links and list rows.
        // Each renderer already reserves its native font height.
        let naturalHeight = font.ascender.rounded() - font.descender.rounded() + font.leading.rounded()
        let leading = max(0, Self.linePitch(font) - naturalHeight)
        Group {
            if canUseText(node) {
                let text = prose.text(node, size: size, bold: bold, alignment: alignment, leading: leading, ascent: font.ascender)
                if node.childCount == 1, let link = node.child(at: 0) as? Markdown.Link,
                   let raw = link.destination, let url = TranscriptAsset.linkURL(raw, cwd: prose.cwd) {
                    text.transcriptLinkHint(url)
                } else { text }
            } else if let block = node as? any BlockMarkup { standardBlock(block) }
            else { standardBlock(Paragraph(node.inlineChildren)) }
        }
        .lineSpacing(leading)
        .padding(EdgeInsets(top: leading / 2, leading: 0, bottom: leading / 2, trailing: 0))
    }

    /// The baseline-to-baseline distance of conversation text.
    static func linePitch(_ font: NSFont) -> CGFloat { font.pointSize * 23 / 15 }

    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.openURL) private var openURL

    private func standardBlock(_ child: any BlockMarkup) -> some View {
        var parsed = result
        parsed.document = Markdown.Document([child])
        // Code binds to the message's selection group like native prose.
        // Other renderers (e.g. image galleries) keep message-local state.
        return MarkdownView(parsed).id(child is CodeBlock ? nil : blockID)
            .environment(\.openURL, OpenURLAction { url in
                if url.isFileURL { openFile(PreviewFile(url: url)) }
                else { openURL(url) }
                return .handled
            })
    }

    private func headingSize(_ level: Int) -> CGFloat {
        let scales = [1.55, 1.3, 1.15, 1.05, 1, 0.95]
        return prose.size * scales[level - 1]
    }

    private func canUseText(_ node: any Markup) -> Bool {
        func requiresView(_ node: any Markup) -> Bool {
            if node is Markdown.Image { return true }
            return node.children.contains(where: requiresView)
        }
        return !requiresView(node)
    }

    private func block(_ child: any Markup) -> some View {
        TranscriptBlocks(result: result, node: child, prose: prose).equatable()
    }

    private var listGap: CGFloat {
        let font = prefs.conversationTypeface.appKitFont(size: prose.size)
        // Rows already sit one line apart. Widen the blank band between them,
        // from one line's baseline to the next line's capitals, by 40%.
        return 0.4 * max(0, Self.linePitch(font) - font.capHeight)
    }

    @ViewBuilder private func blockStack<Content: View>(count: Int, spacing: CGFloat, groupSize: Int = 6,
                                                        @ViewBuilder rows: @escaping (Range<Int>) -> Content) -> some View {
        if count >= 100 {
            MarkdownWindow(count: count, groupSize: groupSize, spacing: spacing,
                           estimatedRowHeight: prose.size * 23 / 15, fromStart: prose.fromStart, rows: rows)
        } else {
            VStack(alignment: .leading, spacing: spacing) { rows(0..<count) }
        }
    }

    private func listRows(_ items: [(offset: Int, element: ListItem)], start: Int?) -> some View {
        blockStack(count: items.count, spacing: listGap, groupSize: 5) { range in
            ForEach(0..<range.count, id: \.self) { index in
                let (offset, item) = items[range.lowerBound + index]
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let check = item.checkbox {
                        Image(systemName: check == .checked ? "checkmark.circle.fill" : "circle")
                    } else {
                        SwiftUI.Text(verbatim: start.map { "\($0 + offset)." } ?? "•")
                    }
                    block(item).selectionPart(offset)
                }
            }
        }.padding(.leading, 10)
    }

    @ViewBuilder private func tableView(_ table: Markdown.Table) -> some View {
        let minimum = TranscriptTableLayout.minimumWidth(columns: table.head.childCount, size: prose.size)
        let rows = visible(table.body.rows)
        if rows.count >= 100, let columns = MarkdownTableColumns(
            table: table, font: prefs.conversationTypeface.appKitFont(size: prose.size),
            heading: prefs.conversationTypeface.appKitFont(size: prose.size, bold: true)
        ) {
            TranscriptTableWidth(minimum: minimum, inColumn: !prose.fromStart && path.count == 2) { limit in
                let widths = columns.widths(fitting: limit)
                let gaps = CGFloat(widths.count - 1) * TranscriptTableLayout.spacing
                MarkdownWindow(count: rows.count + 1, groupSize: 4, spacing: 0,
                               estimatedRowHeight: prose.size * 23 / 15 + 17, fromStart: prose.fromStart) { range in
                    grid(table, rows: rows, range: range, widths: widths)
                }
                .frame(width: widths.reduce(gaps, +))
            }
        } else {
            TranscriptTableWidth(minimum: minimum, inColumn: !prose.fromStart && path.count == 2) { _ in
                grid(table, rows: rows, range: 0..<(rows.count + 1), widths: nil)
            }
        }
    }

    private func grid(_ table: Markdown.Table, rows: [(offset: Int, element: Markdown.Table.Row)],
                      range: Range<Int>, widths: [CGFloat]?) -> some View {
        Grid(alignment: .leading, horizontalSpacing: TranscriptTableLayout.spacing, verticalSpacing: 0) {
            if range.contains(0) { cells(table.head, table: table, widths: widths).selectionPart(0).fontWeight(.semibold) }
            let first = max(1, range.lowerBound)
            ForEach(0..<(range.upperBound - first), id: \.self) { offset in
                let index = first + offset
                Rectangle().fill(PanelColor.ink.opacity(index == 1 ? 0.28 : 0.10))
                    .frame(height: 1).gridCellUnsizedAxes(.horizontal)
                cells(rows[index - 1].element, table: table, widths: widths).selectionPart(index)
            }
        }
    }

    private func cells(_ row: any TableCellContainer, table: Markdown.Table, widths: [CGFloat]? = nil) -> some View {
        GridRow(alignment: .top) {
            ForEach(Array(row.cells.enumerated()), id: \.offset) { index, cell in
                let alignments = table.columnAlignments
                let alignment = alignments.indices.contains(index) ? alignments[index] : nil
                let edge: HorizontalAlignment = alignment == .right ? .trailing : alignment == .center ? .center : .leading
                if cell.colspan > 0 {
                    formatted(cell, bold: row is Markdown.Table.Head,
                              alignment: alignment == .right ? .right : alignment == .center ? .center : .left)
                        .selectionPart(index)
                        .multilineTextAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                        .frame(width: widths?[index], alignment: Alignment(horizontal: edge, vertical: .top))
                        .padding(.vertical, 8).gridCellColumns(Int(cell.colspan)).gridColumnAlignment(edge)
                }
            }
        }
    }
}
