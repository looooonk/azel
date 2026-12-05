import SwiftUI

private struct Hint {
    let text: String
    let anchor: Anchor<CGRect>
}

private struct HintKey: PreferenceKey {
    static var defaultValue: Hint? { nil }
    static func reduce(value: inout Hint?, nextValue: () -> Hint?) { value = nextValue() ?? value }
}

private struct HintAnchor: ViewModifier {
    let text: String
    @State private var hovering = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content.accessibilityHint(text)
            .onHover { inside in
                hovering = inside
                if !inside { visible = false }
            }
            .task(id: hovering) {
                guard hovering else { return }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                visible = true
            }
            .anchorPreference(key: HintKey.self, value: .bounds) { visible ? Hint(text: text, anchor: $0) : nil }
    }
}

extension View {
    func azelHelp(_ text: String) -> some View { modifier(HintAnchor(text: text)) }

    func hintHost() -> some View {
        overlayPreferenceValue(HintKey.self) { hint in
            if let hint {
                GeometryReader { proxy in
                    PanelLayout(placement: PopupPlacement(anchor: proxy[hint.anchor], edge: .below, trailing: false)) {
                        Text(hint.text).font(DesktopFont.font(size: 11)).lineLimit(3).padding(.vertical, 5).padding(.horizontal, 8)
                            .frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: true, vertical: true)
                            .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 6))
                            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(PanelColor.line) }
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
