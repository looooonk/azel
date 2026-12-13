import AppKit
import SwiftUI

/// Single-color artwork inherits the foreground color in each appearance.
enum BrandMark {
    static let openAI = Bundle.module.image(forResource: "OpenAI")!
    // The Claude starburst uses the desktop app’s monochrome tray artwork.
    static let claude = Bundle.module.image(forResource: "Claude")!
    static let gemini = Bundle.module.image(forResource: "Gemini")!
    static let bolt = Bundle.module.image(forResource: "Bolt")!
    static let filledBolt = Bundle.module.image(forResource: "BoltFilled")!

    static func image(_ mark: NSImage, size: CGFloat) -> some View {
        Image(nsImage: mark).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }

    @ViewBuilder
    static func harness(_ harness: Harness, size: CGFloat = 14) -> some View {
        switch harness {
        case .codex: image(openAI, size: size)
        case .claude: image(claude, size: size)
        case .antigravity: image(gemini, size: size)
        }
    }
}
