import SwiftUI

/// Lets rows tell their scroll view that the reader is folding or reshaping them, so the view leaves
/// the content where the reader's change puts it instead of following the end or holding other text.
@MainActor final class FoldingHold {
    private(set) var until: ContinuousClock.Instant?
    var onHold: (() -> Void)?

    /// Call just before applying a change the reader asked for. The hold outlasts its animation.
    func hold() {
        until = .now + .milliseconds(300)
        onHold?()
    }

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
        // Observe this row's edits, but use the latest choice for the
        // message. It may have been toggled through a different row.
        let local = choice
        if let saved = window?.disclosures[key] { return saved }
        if let local, local.key == key { return local.open }
        return fallback()
    }

    func set(_ key: Key, open: Bool) {
        window?.disclosures[key] = open
        // If this row last wrote the very same value, assigning it again
        // won't invalidate the view. Drop its copy and read the window's.
        if window != nil, choice?.key == key, choice?.open == open {
            choice = nil
        } else {
            choice = (key, open)
        }
    }
}
