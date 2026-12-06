import Markdown
import MarkdownView
import SwiftUI

struct TranscriptBlocks: View {
    let result: MarkdownParseResult
    let node: any Markup
    let prose: TranscriptProse

    @Environment(\.transcriptMessageID) private var messageID

    var body: some View {
        switch node {
        case is Markdown.Document, is ListItem:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(node.children.enumerated()), id: \.offset) { index, child in
                    block(child).anchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchor in
                        guard node is Markdown.Document, let messageID else { return [:] }
                        return [TranscriptReadingID(message: messageID, block: index): anchor]
                    }
                }
            }
        case let list as UnorderedList: listRows(Array(list.listItems), start: nil)
        case let list as OrderedList: listRows(Array(list.listItems), start: Int(list.startIndex))
        case is BlockQuote:
            HStack(spacing: 9) {
                Rectangle().fill(PanelColor.secondaryInk).frame(width: 2)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in block(child) }
                }
            }
        case let table as Markdown.Table:
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
                cells(table.head, table: table).fontWeight(.semibold)
                ForEach(Array(table.body.rows.enumerated()), id: \.offset) { index, row in
                    Rectangle().fill(PanelColor.ink.opacity(index == 0 ? 0.28 : 0.10))
                        .frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    cells(row, table: table)
                }
            }.frame(maxWidth: .infinity, alignment: .center)
        case let p as Paragraph where canUseText(p):
            prose.text(p)
        case let h as Heading where canUseText(h):
            prose.text(h, size: headingSize(h.level), bold: true)
                .font(prefs.conversationTypeface.font(size: headingSize(h.level), weight: .bold)).accessibilityAddTraits(.isHeader)
        default:
            // Keep the existing interactive image galleries, code blocks, display math
            // and standalone file links in the MarkdownView renderer.
            if let child = node as? any BlockMarkup { standardBlock(child) }
        }
    }

    @EnvironmentObject private var prefs: DesktopPreferences

    private func standardBlock(_ child: any BlockMarkup) -> MarkdownView {
        var parsed = result
        parsed.document = Markdown.Document([child])
        return MarkdownView(parsed)
    }

    private func headingSize(_ level: Int) -> CGFloat {
        let scales = [1.55, 1.3, 1.15, 1.05, 1, 0.95]
        return prose.size * scales[level - 1]
    }

    private func canUseText(_ node: any Markup) -> Bool {
        if node.childCount == 1, node.child(at: 0) is Markdown.Link { return false }
        func requiresView(_ node: any Markup) -> Bool {
            if node is Markdown.Image { return true }
            if let text = node as? Markdown.Text, text.string.contains("markdownview-math(display:") { return true }
            return node.children.contains(where: requiresView)
        }
        return !requiresView(node)
    }

    private func block(_ child: any Markup) -> TranscriptBlocks {
        TranscriptBlocks(result: result, node: child, prose: prose)
    }

    private func listRows(_ items: [ListItem], start: Int?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let check = item.checkbox {
                        Image(systemName: check == .checked ? "checkmark.circle.fill" : "circle")
                    } else {
                        SwiftUI.Text(verbatim: start.map { "\($0 + offset)." } ?? "•")
                    }
                    block(item)
                }
            }
        }.padding(.leading, 10)
    }

    private func cells(_ row: any TableCellContainer, table: Markdown.Table) -> some View {
        GridRow(alignment: .top) {
            ForEach(Array(row.cells.enumerated()), id: \.offset) { index, cell in
                let alignments = table.columnAlignments
                let alignment = alignments.indices.contains(index) ? alignments[index] : nil
                let edge: HorizontalAlignment = alignment == .right ? .trailing : alignment == .center ? .center : .leading
                if cell.colspan > 0 {
                    Group {
                        if canUseText(cell) {
                            prose.text(cell, bold: row is Markdown.Table.Head,
                                       alignment: alignment == .right ? .right : alignment == .center ? .center : .left)
                        }
                        else { standardBlock(Paragraph(cell.inlineChildren)) }
                    }
                        .multilineTextAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                        .padding(.vertical, 8).gridCellColumns(Int(cell.colspan)).gridColumnAlignment(edge)
                }
            }
        }
    }
}
