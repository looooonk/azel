import AppKit
import CoreText
import SwiftUI

enum Satoshi {
    // Packaged apps and SwiftPM development builds carry the same Fontshare files.
    private static let family: String = {
        let directory = Bundle.main.url(forResource: "Satoshi", withExtension: nil)
            ?? Bundle.module.url(forResource: "Satoshi", withExtension: nil)!
        for name in ["Satoshi-Variable.ttf", "Satoshi-VariableItalic.ttf"] {
            let url = directory.appendingPathComponent(name)
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return "Satoshi Variable"
    }()

    static func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom(family, fixedSize: size).weight(weight)
    }

    static func editorFont(size: CGFloat) -> NSFont? {
        NSFont(name: family, size: size)
    }

    static let caption = Font.custom(family, size: 10, relativeTo: .caption)
    static let callout = Font.custom(family, size: 12, relativeTo: .callout)
    static let headline = Font.custom(family, size: 13, relativeTo: .headline).weight(.semibold)
}

enum ConversationTypeface: String, CaseIterable {
    case satoshi = "Satoshi"
    case system = "macOS System"
    case rounded = "Rounded"
    case serif = "Serif"
    case monospaced = "Monospaced"

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .satoshi: Satoshi.font(size: size, weight: weight)
        case .system: .system(size: size, weight: weight)
        case .rounded: .system(size: size, weight: weight, design: .rounded)
        case .serif: .system(size: size, weight: weight, design: .serif)
        case .monospaced: .system(size: size, weight: weight, design: .monospaced)
        }
    }
}
