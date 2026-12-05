import AppKit
import SwiftUI

/// Single-color artwork inherits the foreground color in each appearance.
enum BrandMark {
    static let orbit = NSImage(data: Data(PackageResources.Orbit_png))!
    static let openAI = NSImage(data: Data(PackageResources.OpenAI_png))!
    // The Claude starburst uses the desktop app’s monochrome tray artwork.
    static let claude = NSImage(data: Data(PackageResources.Claude_png))!
    static let bolt = NSImage(data: Data(PackageResources.Bolt_png))!
    static let filledBolt = NSImage(data: Data(PackageResources.BoltFilled_png))!

    static func image(_ mark: NSImage, size: CGFloat) -> some View {
        Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }

    static func harness(_ harness: Harness, size: CGFloat = 14) -> some View {
        image(harness == .codex ? openAI : claude, size: size)
    }
}
