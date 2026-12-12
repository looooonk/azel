import SwiftUI

struct TextSizeControl: View {
    @Binding var size: Double

    var body: some View {
        HStack(spacing: 0) {
            SymbolButton(title: "Decrease text size", symbol: "minus", side: 26) {
                size = max(12, size - 1)
            }.disabled(size <= 12)
            Text("\(Int(size)) pt").monospacedDigit().frame(width: 46)
            SymbolButton(title: "Increase text size", symbol: "plus", side: 26) {
                size = min(20, size + 1)
            }.disabled(size >= 20)
        }
        .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(PanelColor.line).allowsHitTesting(false) }
        .fixedSize()
    }
}

struct ContrastSlider: View {
    let value: Int
    let commit: (Int) -> Void
    @GestureState private var draft: Int?
    @State private var hovered = false
    @Environment(\.desktopMotion) private var motion
    private let range = ChromeTheme.contrastRange

    private func adjust(_ direction: Int) {
        commit(min(range.upperBound, max(range.lowerBound, value + direction)))
    }

    var body: some View {
        let current = draft ?? value
        HStack(spacing: 10) {
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - 16)
                let span = CGFloat(range.upperBound - range.lowerBound)
                let x = width * CGFloat(current - range.lowerBound) / span
                ZStack(alignment: .leading) {
                    Capsule().fill(PanelColor.ink.opacity(0.14)).frame(height: 6)
                    Capsule().fill(PanelColor.accent).frame(width: x + 8, height: 6)
                    Circle().fill(PanelColor.ink).frame(width: 16, height: 16)
                        .overlay { Circle().strokeBorder(PanelColor.canvas, lineWidth: 2) }
                        .scaleEffect(hovered || draft != nil ? 1.12 : 1)
                        .animation(motion, value: hovered)
                        .offset(x: x)
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                // Each theme change redraws the window. Commit only on release.
                .gesture(DragGesture(minimumDistance: 0)
                    .map { drag in
                        let fraction = min(1, max(0, (drag.location.x - 8) / width))
                        return range.lowerBound + Int((fraction * span).rounded())
                    }
                    .updating($draft) { next, draft, _ in draft = next }
                    .onEnded(commit))
            }
            .frame(width: 150, height: 26)
            .focusable()
            .onKeyPress(.leftArrow) { adjust(-1); return .handled }
            .onKeyPress(.rightArrow) { adjust(1); return .handled }
            Text("\(current)").monospacedDigit().frame(width: 28, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Contrast")
        .accessibilityValue("\(current)")
        .accessibilityAdjustableAction { adjust($0 == .increment ? 1 : -1) }
    }
}
