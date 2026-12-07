import SwiftUI

/// Lets rows tell their scroll view that the reader is folding or reshaping them, so the view leaves
/// the content where the reader's change puts it instead of following the end or holding other text.
@MainActor final class FoldingHold {
    private var until: ContinuousClock.Instant?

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
