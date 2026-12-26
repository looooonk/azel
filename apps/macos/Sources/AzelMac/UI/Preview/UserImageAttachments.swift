import SwiftUI

struct UserImageAttachments: View {
    let images: [TranscriptAsset]
    let cwd: String
    @Environment(\.openTranscriptImages) private var open

    var body: some View {
        ThumbnailRows {
            ForEach(images.indices, id: \.self) { index in
                let asset = images[index]
                Button {
                    open?(TranscriptImageGroup(assets: images, cwd: cwd, index: index))
                } label: {
                    AssetImage(asset: asset, cwd: cwd, pixels: 240, contentMode: .fill)
                        .frame(width: ThumbnailRows.side, height: ThumbnailRows.side)
                        .background(PanelColor.strip)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelColor.line) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).linkPointer()
                .accessibilityLabel("Open image \(index + 1) of \(images.count)")
            }
        }
    }
}

/// Wrap to the available pane width, aligning even a partial row with the bubble.
private struct ThumbnailRows: Layout {
    static let side: CGFloat = 80
    let gap: CGFloat = 8

    private func columns(width: CGFloat?, count: Int) -> Int {
        let full = CGFloat(count) * (Self.side + gap)
        return max(1, min(count, Int((min(width ?? full, full) + gap) / (Self.side + gap))))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let count = columns(width: proposal.width, count: subviews.count)
        let rows = (subviews.count + count - 1) / count
        return CGSize(width: CGFloat(count) * (Self.side + gap) - gap,
                      height: CGFloat(rows) * (Self.side + gap) - gap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = columns(width: bounds.width, count: subviews.count)
        for (index, view) in subviews.enumerated() {
            let row = index / count, column = index % count
            let rowCount = min(count, subviews.count - row * count)
            let x = bounds.maxX - CGFloat(rowCount - column) * (Self.side + gap) + gap
            view.place(at: CGPoint(x: x, y: bounds.minY + CGFloat(row) * (Self.side + gap)),
                       proposal: ProposedViewSize(width: Self.side, height: Self.side))
        }
    }
}
