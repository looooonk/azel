import Foundation
import Markdown

/// Copy and speech need the labels the reader sees, with the boundaries
/// between blocks intact. AttributedString.characters drops those boundaries.
enum TranscriptPlainText {
    static func render(_ source: String, cwd: String) -> String {
        let text = TranscriptFileCitations.markdown(source, cwd: cwd)
        return render(Document(parsing: text))
    }

    private static func render(_ node: any Markup) -> String {
        switch node {
        case let code as InlineCode:
            return code.code
        case let code as CodeBlock:
            return withoutFinalNewline(code.code)
        case let html as HTMLBlock:
            return withoutFinalNewline(html.rawHTML)
        case is ThematicBreak:
            return "—"
        case let list as OrderedList:
            return list.listItems.enumerated().map { index, item in
                row(item, marker: "\(Int(list.startIndex) + index).")
            }.joined(separator: "\n")
        case let list as UnorderedList:
            return list.listItems.map { row($0, marker: "•") }.joined(separator: "\n")
        case let table as Markdown.Table:
            func line(_ row: any TableCellContainer) -> String {
                row.cells.map { render($0) }.joined(separator: "\t")
            }
            return ([line(table.head)] + table.body.rows.map { line($0) }).joined(separator: "\n")
        case is ListItem:
            return node.children.map(render).joined(separator: "\n")
        case let inline as any InlineMarkup where inline.childCount == 0:
            return inline.plainText
        case is any InlineContainer:
            return node.children.map(render).joined()
        default:
            return node.children.map(render).joined(separator: "\n\n")
        }
    }

    private static func row(_ item: ListItem, marker: String) -> String {
        let prefix = item.checkbox.map { $0 == .checked ? "[x]" : "[ ]" } ?? marker
        return prefix + " " + render(item).replacingOccurrences(of: "\n", with: "\n  ")
    }

    private static func withoutFinalNewline(_ text: String) -> String {
        text.last == "\n" ? String(text.dropLast()) : text
    }
}
