import SwiftUI

/// While reading older turns, measuring a new turn above the viewport
/// would move every visible row. Let the leading spacer take up small
/// differences until the scroll ends. With no room or no common row,
/// use natural heights and let the normal reading bookmark compensate.
struct TranscriptStack: Layout {
    struct Bookmark: Equatable {
        let id: String
        let offset: CGFloat
    }

    enum Row: LayoutValueKey {
        case spacer(CGFloat)
        case held(CGFloat)
        case turn
        static let defaultValue = Row.turn
    }

    let spacing: CGFloat
    let viewportHeight: CGFloat

    private func sizes(_ width: CGFloat?, _ views: Subviews) -> [CGSize] {
        let column = ProposedViewSize(width: width, height: nil)
        var result: [CGSize] = []
        result.reserveCapacity(views.count)
        var leading: CGFloat?
        var top: CGFloat = 0
        for view in views {
            let size: CGSize
            switch view[Row.self] {
            case .spacer(let height):
                if result.isEmpty { leading = height }
                size = CGSize(width: width.flatMap { $0.isFinite ? $0 : nil } ?? 10, height: height)
            case .held(let offset):
                let delta = offset - top
                // Limit the change to one screen and to 5% of the space.
                // A jump or an unusually tall row can exhaust that margin.
                if let leading, abs(delta) <= min(viewportHeight, leading * 0.05) {
                    result[0].height += delta
                }
                size = view.sizeThatFits(column)
            case .turn:
                size = view.sizeThatFits(column)
            }
            result.append(size)
            top += size.height + spacing
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = sizes(proposal.width, subviews)
        let width = rows.lazy.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        let rows = sizes(bounds.width, subviews)
        for (row, view) in zip(rows, subviews) {
            let size = ProposedViewSize(width: bounds.width, height: row.height)
            view.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: size)
            y += row.height + spacing
        }
    }
}
