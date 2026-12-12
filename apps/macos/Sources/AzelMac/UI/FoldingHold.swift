import SwiftUI

/// Lets rows tell their scroll view that the reader is folding or reshaping them, so the view leaves
/// the content where the reader's change puts it instead of following the end or holding other text.
@MainActor final class FoldingHold {
    private(set) var until: ContinuousClock.Instant?

    /// Call just before applying a change the reader asked for. The hold outlasts its animation.
    func hold() { until = .now + .milliseconds(300) }

    /// Whether a change the reader asked for may still be laying out or animating.
    var active: Bool { until.map { .now < $0 } ?? false }
}

private enum FoldingHoldKey: EnvironmentKey {
    static let defaultValue: FoldingHold? = nil
}

extension EnvironmentValues {
    var foldingHold: FoldingHold? {
        get { self[FoldingHoldKey.self] }
        set { self[FoldingHoldKey.self] = newValue }
    }
}

/// A virtualized row loses its SwiftUI state when it scrolls out of the
/// window. Keep the reader's explicit choices for this transcript, leaving
/// untouched rows free to follow the appearance settings. Only the clicked
/// row observes the change.
@MainActor
struct TranscriptDisclosure: DynamicProperty {
    enum Key: Hashable {
        case work(String)
        case request(String)
        case tools(String)
        case output(String)
    }

    @Environment(\.transcriptWindow) private var window
    @State private var choice: (key: Key, open: Bool)?

    func isOpen(_ key: Key, fallback: @autoclosure () -> Bool = false) -> Bool {
        if let choice, choice.key == key { return choice.open }
        return window?.disclosures[key] ?? fallback()
    }

    func set(_ key: Key, open: Bool) {
        choice = (key, open)
        window?.disclosures[key] = open
    }
}
