import AppKit
import SwiftUI

/// Resolve Escape at the window, including when an AppKit field editor has focus.
/// Overlays publish their action after the content they cover.
private enum EscapeActionKey: PreferenceKey {
    static var defaultValue: (() -> Void)? { nil }
    static func reduce(value: inout (() -> Void)?, nextValue: () -> (() -> Void)?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    func workspaceEscape(_ action: @escaping () -> Void) -> some View {
        preference(key: EscapeActionKey.self, value: action)
    }

    func workspaceEscapeHost() -> some View {
        backgroundPreferenceValue(EscapeActionKey.self) { action in
            if let action { EscapeButton(action: action).frame(width: 0, height: 0).accessibilityHidden(true) }
        }
    }
}

private struct EscapeButton: NSViewRepresentable {
    let action: () -> Void

    final class Button: NSButton {
        var dismiss: (() -> Void)?
        @objc func closeLayer() { dismiss?() }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
            return super.performKeyEquivalent(with: event)
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        // An AppKit button can draw its default title outside a zero-sized
        // SwiftUI frame, behind translucent overlays and empty previews.
        button.title = ""
        button.isBordered = false
        button.target = button
        button.action = #selector(Button.closeLayer)
        button.keyEquivalent = "\u{1b}"
        button.keyEquivalentModifierMask = []
        button.refusesFirstResponder = true
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? { .zero }

    func updateNSView(_ button: Button, context: Context) { button.dismiss = action }
}
