import SwiftUI

private struct DesktopMotionKey: EnvironmentKey {
    static let defaultValue: Animation? = .easeOut(duration: 0.16)
}

extension EnvironmentValues {
    var desktopMotion: Animation? {
        get { self[DesktopMotionKey.self] }
        set { self[DesktopMotionKey.self] = newValue }
    }
}
