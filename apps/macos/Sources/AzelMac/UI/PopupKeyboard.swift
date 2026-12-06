import SwiftUI

private struct PopupRowID: Equatable {
    let id: UUID
    var selected = false
    var search = false
}

private enum PopupRowsKey: PreferenceKey {
    static var defaultValue: [PopupRowID] { [] }
    static func reduce(value: inout [PopupRowID], nextValue: () -> [PopupRowID]) { value += nextValue() }
}

private enum PopupRowFocusKey: EnvironmentKey {
    static let defaultValue: FocusState<UUID?>.Binding? = nil
}

extension EnvironmentValues {
    var popupRowFocus: FocusState<UUID?>.Binding? {
        get { self[PopupRowFocusKey.self] }
        set { self[PopupRowFocusKey.self] = newValue }
    }
}

/// Buttons opt in to menu selection. Other controls keep their own key bindings.
struct PopupMenuButton<Label: View>: View {
    @Environment(\.popupRowFocus) private var focus
    @Environment(\.isEnabled) private var enabled
    @State private var id = UUID()
    var selected = false
    var showsFocusRing = true
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let focus {
            Button(action: action, label: label)
                .focusable().focusEffectDisabled()
                .focused(focus, equals: id)
                .onKeyPress(.return) {
                    guard enabled else { return .ignored }
                    // Native key delivery can happen inside a SwiftUI focus update.
                    DispatchQueue.main.async(execute: action)
                    return .handled
                }
                .overlay {
                    if showsFocusRing, focus.wrappedValue == id {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(PanelColor.accent, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .id(id)
                .preference(key: PopupRowsKey.self, value: enabled ? [PopupRowID(id: id, selected: selected)] : [])
        } else {
            Button(action: action, label: label)
        }
    }
}

/// Include an editable or adjustable control in Up/Down navigation while preserving its editing keys.
struct PopupKeyboardControl: ViewModifier {
    @Environment(\.popupRowFocus) private var focus
    let id: UUID
    var search = false

    func body(content: Content) -> some View {
        if let focus {
            content.focused(focus, equals: id)
                .preference(key: PopupRowsKey.self, value: [PopupRowID(id: id, search: search)])
        } else { content }
    }
}

struct PopupKeyboardNavigation: ViewModifier {
    @FocusState private var focus: UUID?
    @State private var rows: [PopupRowID] = []

    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content
                .environment(\.popupRowFocus, $focus)
                .onPreferenceChange(PopupRowsKey.self) { newRows in
                    let previous = rows
                    rows = newRows
                    guard let first = newRows.first, !newRows.contains(where: { $0.id == focus }) else { return }
                    let enteringMenu = Set(previous.map(\.id)).isDisjoint(with: newRows.map(\.id))
                    if enteringMenu || previous.contains(where: { $0.id == focus }) {
                        focus = (newRows.first(where: \.search) ?? newRows.first(where: \.selected) ?? first).id
                    }
                }
                .onKeyPress(.downArrow) { move(1, scroll: scroll) }
                .onKeyPress(.upArrow) { move(-1, scroll: scroll) }
        }
    }

    private func move(_ step: Int, scroll: ScrollViewProxy) -> KeyPress.Result {
        guard let index = rows.firstIndex(where: { $0.id == focus }) else { return .ignored }
        let next = rows[(index + step + rows.count) % rows.count].id
        scroll.scrollTo(next, anchor: .center)
        focus = next
        return .handled
    }
}
