import AppKit
import SwiftUI

/// Single-color artwork inherits the foreground color in each appearance.
enum BrandMark {
    static let openAI = NSImage(data: Data(PackageResources.OpenAI_png))!
    // The Claude starburst uses the desktop app’s monochrome tray artwork.
    static let claude = NSImage(data: Data(PackageResources.Claude_png))!
    static let bolt = NSImage(data: Data(PackageResources.Bolt_png))!
    static let filledBolt = NSImage(data: Data(PackageResources.BoltFilled_png))!

    static func image(_ mark: NSImage, size: CGFloat) -> some View {
        Image(nsImage: mark).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }

    @ViewBuilder
    static func harness(_ harness: Harness, size: CGFloat = 14) -> some View {
        switch harness {
        case .codex: image(openAI, size: size)
        case .claude: image(claude, size: size)
        // Azel marks Antigravity with its own glyph, not Google's logo.
        case .antigravity:
            Image(systemName: "triangle.fill").resizable().scaledToFit()
                .frame(width: size * 0.78, height: size * 0.78).frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}
