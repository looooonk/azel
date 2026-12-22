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

/// A key repeat can arrive before SwiftUI moves focus. Keep the remaining
/// moves until the lazy stack has published the rows around the new focus.
@MainActor @Observable private final class PopupMovement {
    var showsKeyboardFocus = false
    var destination: UUID?
    var steps = 0
    var confirm = false
    var activate: UUID?

    func clear() {
        showsKeyboardFocus = false
        destination = nil
        steps = 0
        confirm = false
        activate = nil
    }
}

private enum PopupMovementKey: EnvironmentKey {
    static let defaultValue: PopupMovement? = nil
}

extension EnvironmentValues {
    fileprivate var popupMovement: PopupMovement? {
        get { self[PopupMovementKey.self] }
        set { self[PopupMovementKey.self] = newValue }
    }

    var popupRowFocus: FocusState<UUID?>.Binding? {
        get { self[PopupRowFocusKey.self] }
        set { self[PopupRowFocusKey.self] = newValue }
    }
}

/// Buttons opt in to menu selection. Other controls keep their own key bindings.
struct PopupMenuButton<Label: View>: View {
    @Environment(\.popupRowFocus) private var focus
    @Environment(\.popupMovement) private var movement
    @Environment(\.isEnabled) private var enabled
    @State private var id = UUID()
    var selected = false
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let focus {
            Button(action: action, label: label)
                .focusable().focusEffectDisabled()
                .focused(focus, equals: id)
                .onKeyPress(.return) {
                    guard enabled else { return .ignored }
                    if let movement, movement.destination != nil {
                        movement.confirm = true
                        return .handled
                    }
                    // Native key delivery can happen inside a SwiftUI focus update.
                    DispatchQueue.main.async(execute: action)
                    return .handled
                }
                .onChange(of: movement?.activate, initial: true) { _, target in
                    guard enabled, target == id, focus.wrappedValue == id else { return }
                    movement?.activate = nil
                    DispatchQueue.main.async(execute: action)
                }
                .background {
                    if movement?.showsKeyboardFocus == true, focus.wrappedValue == id {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(PanelColor.hover)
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
    @State private var movement = PopupMovement()

    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content
                .environment(\.popupRowFocus, $focus)
                .environment(\.popupMovement, movement)
                .onPreferenceChange(PopupRowsKey.self) { newRows in
                    let previous = rows
                    rows = newRows
                    if let destination = movement.destination, !newRows.isEmpty, !newRows.contains(where: { $0.id == destination }) {
                        movement.clear()
                    }
                    guard let first = newRows.first, !newRows.contains(where: { $0.id == focus }) else { return }
                    let enteringMenu = Set(previous.map(\.id)).isDisjoint(with: newRows.map(\.id))
                    if enteringMenu || previous.contains(where: { $0.id == focus }) {
                        // Keep Return ready without highlighting an automatically focused row.
                        movement.showsKeyboardFocus = false
                        focus = (newRows.first(where: \.search) ?? newRows.first(where: \.selected) ?? first).id
                    }
                }
                .onDisappear { movement.clear() }
                .onChange(of: focus) { _, current in
                    // The old responder can resign before the new one
                    // receives focus, leaving a transient nil in between.
                    guard let current, movement.destination != nil else { return }
                    guard current == movement.destination else { movement.clear(); return }
                    Task { @MainActor in
                        // Wait for preference delivery after the scroll. A
                        // lazy list reports only the buttons it has laid out.
                        if movement.steps != 0 {
                            try? await Task.sleep(for: .milliseconds(24))
                        } else {
                            await Task.yield()
                        }
                        advance(from: current, scroll: scroll)
                    }
                }
                .onKeyPress(.downArrow) { move(1, scroll: scroll) }
                .onKeyPress(.upArrow) { move(-1, scroll: scroll) }
                .onKeyPress(.tab) {
                    movement.showsKeyboardFocus = true
                    return .ignored
                }
        }
    }

    private func move(_ step: Int, scroll: ScrollViewProxy) -> KeyPress.Result {
        guard let current = focus, rows.contains(where: { $0.id == current }) else { return .ignored }
        movement.showsKeyboardFocus = true
        // With only one choice there is no focus change to wait for.
        // Let an immediate Return activate the current button as usual.
        guard rows.count > 1 else { return .handled }
        if !movement.confirm { movement.steps += step }
        if movement.destination == nil {
            // Drain keys received in the same AppKit dispatch before
            // changing responders, especially Return at the end of a burst.
            movement.destination = current
            DispatchQueue.main.async { advance(from: current, scroll: scroll) }
        }
        return .handled
    }

    private func advance(from current: UUID, scroll: ScrollViewProxy) {
        guard movement.destination == current else { return }
        guard current == focus, let index = rows.firstIndex(where: { $0.id == current }) else { movement.clear(); return }
        if movement.steps == 0 {
            movement.destination = nil
            if movement.confirm {
                movement.confirm = false
                movement.activate = current
            }
            return
        }
        // Walk adjacent enabled rows, just like individually delivered key
        // repeats. On macOS 15 a jump to the last reported lazy child can
        // recycle the focused view before its successor accepts focus.
        let direction = movement.steps.signum()
        movement.steps -= direction
        let next = rows[(index + direction + rows.count) % rows.count].id
        guard next != focus else { movement.clear(); return }
        movement.destination = next
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scroll.scrollTo(next, anchor: .center)
            focus = next
        }
    }
}
