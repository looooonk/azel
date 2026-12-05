import AppKit
import CoreText
import SwiftUI

/// The interface font chosen in Settings › Appearance, Geist unless the user picks another.
enum DesktopFont {
    /// Geist ships with Azel under the SIL Open Font License.
    static let standardFamily = "Geist"
    fileprivate static let openSansFamily = register(directory: "OpenSans", family: "Open Sans")
    fileprivate static let satoshiFamily = register(directory: "Satoshi", family: "Satoshi Variable")
    private static let geistFamily = register(directory: "Geist", family: standardFamily)
    private static let bundled = [openSansFamily, satoshiFamily, geistFamily]

    /// Registers a bundled variable family. A missing folder leaves SwiftUI on the system font.
    private static func register(directory: String, family: String) -> String {
        guard let folder = Bundle.main.url(forResource: directory, withExtension: nil)
            ?? Bundle.module.url(forResource: directory, withExtension: nil) else { return family }
        for style in ["Variable", "VariableItalic"] {
            let url = folder.appendingPathComponent("\(directory)-\(style).ttf")
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return family
    }

    /// The interface family, or `nil` for the system font.
    static var family: String? {
        _ = bundled
        return ThemeRuntime.shared.uiFont
    }

    static func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard let family else { return .system(size: size, weight: weight) }
        return .custom(family, fixedSize: size).weight(weight)
    }

    static func editorFont(size: CGFloat) -> NSFont? {
        family.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }

    static var caption: Font { relative(size: 10, to: .caption) }
    static var callout: Font { relative(size: 12, to: .callout) }
    static var headline: Font { relative(size: 13, to: .headline).weight(.semibold) }

    private static func relative(size: CGFloat, to style: Font.TextStyle) -> Font {
        family.map { .custom($0, size: size, relativeTo: style) } ?? .system(size: size)
    }

    /// Font families the user can choose, including the ones bundled with Azel.
    static func installedFamilies() -> [String] {
        let system = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
        let registered = bundled.filter { NSFont(name: $0, size: 12) != nil }
        return Set(system + registered).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The installed family named `name`, ignoring case, or `nil` when this Mac can't draw it.
    static func installedFamily(_ name: String) -> String? {
        installedFamilies().first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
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
        case .openSans: return NSFont(name: DesktopFont.openSansFamily, size: size) ?? system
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
        case .openSans: .custom(DesktopFont.openSansFamily, fixedSize: size).weight(weight)
        case .satoshi: .custom(DesktopFont.satoshiFamily, fixedSize: size).weight(weight)
        case .system: .system(size: size, weight: weight)
        case .rounded: .system(size: size, weight: weight, design: .rounded)
        case .serif: .system(size: size, weight: weight, design: .serif)
        case .monospaced: .system(size: size, weight: weight, design: .monospaced)
        }
    }
}
