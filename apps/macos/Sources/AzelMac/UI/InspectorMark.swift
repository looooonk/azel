import SwiftUI

/// Outline artwork from the conversation-details, changes and sources controls.
enum InspectorMark: View {
    case details, branch, sources

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 16, y: size.height / 16)
            var path = Path()
            func ring(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                path.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            switch self {
            case .details:
                for y: CGFloat in [4, 12] {
                    ring(3.1, y, 2.1)
                    path.move(to: CGPoint(x: 8, y: y))
                    path.addLine(to: CGPoint(x: 14.6, y: y))
                }
            case .branch:
                ring(4, 3, 1.9); ring(4, 13, 1.9); ring(12.3, 3, 1.9)
                path.move(to: CGPoint(x: 4, y: 4.9))
                path.addLine(to: CGPoint(x: 4, y: 11.1))
                path.move(to: CGPoint(x: 12.3, y: 4.9))
                path.addQuadCurve(to: CGPoint(x: 9, y: 8), control: CGPoint(x: 12.3, y: 8))
                path.addLine(to: CGPoint(x: 7, y: 8))
                path.addQuadCurve(to: CGPoint(x: 4, y: 11.1), control: CGPoint(x: 4, y: 8))
            case .sources:
                ring(4, 11.5, 2.8); ring(12, 4.5, 2.8)
                path.move(to: CGPoint(x: 6.2, y: 9.6))
                path.addLine(to: CGPoint(x: 9.8, y: 6.4))
            }
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
        }.frame(width: 14, height: 14).accessibilityHidden(true)
    }
}
