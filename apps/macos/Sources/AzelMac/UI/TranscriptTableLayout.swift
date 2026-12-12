import SwiftUI

/// Let short tables center at their intrinsic width. If a wide table
/// would squeeze words into vertical strips, scroll just the table.
struct TranscriptTableWidth<Content: View>: View {
    let minimum: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView(.horizontal) {
            TranscriptTableLayout(viewport: viewport, limit: max(viewport, minimum)) { content() }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }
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
