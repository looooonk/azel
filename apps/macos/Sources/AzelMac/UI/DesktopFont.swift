import AppKit
import CoreText
import SwiftUI

enum DesktopFont {
    fileprivate static let family = register(directory: "OpenSans", family: "Open Sans")
    fileprivate static let satoshiFamily = register(directory: "Satoshi", family: "Satoshi Variable")

    private static func register(directory: String, family: String) -> String {
        let folder = Bundle.main.url(forResource: directory, withExtension: nil)
            ?? Bundle.module.url(forResource: directory, withExtension: nil)!
        for style in ["Variable", "VariableItalic"] {
            let url = folder.appendingPathComponent("\(directory)-\(style).ttf")
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return family
    }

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
    case openSans = "Open Sans"
    case satoshi = "Satoshi"
    case system = "macOS System"
    case rounded = "Rounded"
    case serif = "Serif"
    case monospaced = "Monospaced"

    func appKitFont(size: CGFloat) -> NSFont {
        let system = NSFont.systemFont(ofSize: size)
        switch self {
        case .openSans: return NSFont(name: DesktopFont.family, size: size) ?? system
        case .satoshi: return NSFont(name: DesktopFont.satoshiFamily, size: size) ?? system
        case .system: return system
        case .monospaced: return .monospacedSystemFont(ofSize: size, weight: .regular)
        case .rounded, .serif:
            let design: NSFontDescriptor.SystemDesign = self == .rounded ? .rounded : .serif
            return system.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? system
        }
    }

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .openSans: DesktopFont.font(size: size, weight: weight)
        case .satoshi: .custom(DesktopFont.satoshiFamily, fixedSize: size).weight(weight)
        case .system: .system(size: size, weight: weight)
        case .rounded: .system(size: size, weight: weight, design: .rounded)
        case .serif: .system(size: size, weight: weight, design: .serif)
        case .monospaced: .system(size: size, weight: weight, design: .monospaced)
        }
    }
}
