import Markdown
import SwiftUI

/// Let short tables center at their intrinsic width. If a wide table
/// would squeeze words into vertical strips, scroll just the table.
struct TranscriptTableWidth<Content: View>: View {
    let minimum: CGFloat
    let inColumn: Bool
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.markdownLayout) private var layout
    @State private var measured: CGFloat?

    // Top-level answer and preview tables fill the text column. Use its
    // width until the scroll view reports its own, avoiding a first layout
    // of every cell squeezed into five em. Quotes and bubbles can be narrower.
    private var viewport: CGFloat { measured ?? (inColumn ? layout?.width ?? 0 : 0) }

    var body: some View {
        ScrollView(.horizontal) {
            let limit = max(viewport, minimum)
            TranscriptTableLayout(viewport: viewport, limit: limit) { content(limit) }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measured = $0 }
    }
}

struct TranscriptTableLayout: Layout {
    static let spacing: CGFloat = 18

    /// Allow five em per column on average. The grid distributes that
    /// space according to its contents and can shrink to fit short cells.
    static func minimumWidth(columns: Int, size: CGFloat) -> CGFloat {
        CGFloat(max(1, columns)) * size * 5 + CGFloat(max(0, columns - 1)) * spacing
    }

    let viewport: CGFloat
    let limit: CGFloat
    private var proposal: ProposedViewSize { ProposedViewSize(width: limit, height: nil) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(self.proposal) else { return .zero }
        return CGSize(width: max(viewport, size.width), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: self.proposal)
    }
}

/// A large grid lays out in groups. Measure its columns independently of
/// which group is on screen, or every scroll can shift every column.
struct MarkdownTableColumns {
    private let ideal: [CGFloat]
    private let space: CGFloat

    init?(table: Markdown.Table, font: NSFont, heading: NSFont) {
        let count = table.head.childCount
        guard count > 0 else { return nil }
        var widths = [CGFloat](repeating: 1, count: count)
        func measure(_ row: any TableCellContainer, font: NSFont) -> Bool {
            guard row.childCount == count else { return false }
            for (index, cell) in row.cells.enumerated() {
                guard cell.colspan == 1, cell.rowspan == 1 else { return false }
                let text = cell.plainText as NSString
                let width = text.size(withAttributes: [.font: font]).width
                // Leave room for emphasis, inline code and file-link icons.
                widths[index] = max(widths[index], ceil(width * 1.08) + 2)
            }
            return true
        }
        guard measure(table.head, font: heading) else { return nil }
        for row in table.body.rows where !measure(row, font: font) { return nil }
        ideal = widths
        space = CGFloat(count - 1) * TranscriptTableLayout.spacing
    }

    /// Grant short columns their intrinsic width, then share what's left
    /// evenly among the columns that need to wrap.
    func widths(fitting width: CGFloat) -> [CGFloat] {
        var remaining = max(0, width - space)
        var widths = ideal
        for (offset, index) in ideal.indices.sorted(by: { ideal[$0] < ideal[$1] }).enumerated() {
            let share = (remaining / CGFloat(widths.count - offset)).rounded(.down)
            widths[index] = max(1, min(share, ideal[index]))
            remaining -= widths[index]
        }
        return widths
    }
}
