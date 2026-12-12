import AppKit
import CoreText
import SwiftUI

/// The interface font chosen in Settings › Appearance, Geist unless the user picks another.
enum DesktopFont {
    /// Geist ships with Azel under the SIL Open Font License.
    static let standardFamily = "Geist"
    private static let openSans = "Open Sans"
    private static let satoshi = "Satoshi Variable"
    fileprivate static let openSansFamily = register(directory: "OpenSans", family: openSans)
    fileprivate static let satoshiFamily = register(directory: "Satoshi", family: satoshi)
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

    /// Loading every variable face blocks the first layout. The family
    /// picker still registers all three before it enumerates the choices.
    private static func resolved(_ family: String) -> String {
        switch family {
        case standardFamily: geistFamily
        case openSans: openSansFamily
        case satoshi: satoshiFamily
        default: family
        }
    }

    /// The interface family, or `nil` for the system font.
    static var family: String? {
        ThemeRuntime.shared.uiFont.map(resolved)
    }

    static func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard let family else { return .system(size: size, weight: weight) }
        return .custom(family, fixedSize: size).weight(weight)
    }

    static func editorFont(size: CGFloat) -> NSFont? {
        family.flatMap { appKitFont(family: $0, size: size) } ?? .systemFont(ofSize: size)
    }

    /// The regular face of `family`. `NSFont(name:)` only matches face names, which differ from
    /// the family name for many installed fonts.
    static func appKitFont(family: String, size: CGFloat) -> NSFont? {
        let family = resolved(family)
        return NSFont(name: family, size: size)
            ?? NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
    }

    static var caption: Font { relative(size: 10, to: .caption) }
    static var callout: Font { relative(size: 12, to: .callout) }
    static var headline: Font { relative(size: 13, to: .headline).weight(.semibold) }

    private static func relative(size: CGFloat, to style: Font.TextStyle) -> Font {
        family.map { .custom($0, size: size, relativeTo: style) } ?? .system(size: size)
    }

    /// Font families the user can choose, including the ones bundled with Azel.
    static func installedFamilies() -> [String] {
        let registered = bundled.filter { appKitFont(family: $0, size: 12) != nil }
        let system = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
        return Set(system + registered).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The installed family named `name`, ignoring case, or `nil` when this Mac can't draw it.
    static func installedFamily(_ name: String) -> String? {
        installedFamilies().first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}

/// The chat message font. The default follows the interface font; the others are explicit overrides.
enum ConversationTypeface: String, CaseIterable {
    case interface = "Interface"
    case openSans = "Open Sans"
    case satoshi = "Satoshi"
    case system = "macOS System"
    case rounded = "Rounded"
    case serif = "Serif"
    case monospaced = "Monospaced"

    var title: String { self == .interface ? "Use interface font" : rawValue }

    /// Resolved fonts by face, interface family and size. Every paragraph asks for one on each update,
    /// and resolving a family by name is slow.
    private static let resolved: NSCache<NSString, NSFont> = {
        let cache = NSCache<NSString, NSFont>()
        cache.countLimit = 64
        return cache
    }()

    /// The face at `size`, bold for headings. Converting to bold searches the family's members, which
    /// is as slow as resolving it.
    func appKitFont(size: CGFloat, bold: Bool = false) -> NSFont {
        let key = "\(rawValue)|\(DesktopFont.family ?? "")|\(size)|\(bold)" as NSString
        if let font = Self.resolved.object(forKey: key) { return font }
        let regular = resolveAppKitFont(size: size)
        let font = bold ? NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask) : regular
        Self.resolved.setObject(font, forKey: key)
        return font
    }

    private func resolveAppKitFont(size: CGFloat) -> NSFont {
        let system = NSFont.systemFont(ofSize: size)
        switch self {
        case .interface: return DesktopFont.family.flatMap { DesktopFont.appKitFont(family: $0, size: size) } ?? system
        case .openSans: return DesktopFont.appKitFont(family: DesktopFont.openSansFamily, size: size) ?? system
        case .satoshi: return DesktopFont.appKitFont(family: DesktopFont.satoshiFamily, size: size) ?? system
        case .system: return system
        case .monospaced: return .monospacedSystemFont(ofSize: size, weight: .regular)
        case .rounded, .serif:
            let design: NSFontDescriptor.SystemDesign = self == .rounded ? .rounded : .serif
            return system.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? system
        }
    }

    func font(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        switch self {
        case .interface: DesktopFont.font(size: size, weight: weight)
        case .openSans: .custom(DesktopFont.openSansFamily, fixedSize: size).weight(weight)
        case .satoshi: .custom(DesktopFont.satoshiFamily, fixedSize: size).weight(weight)
        case .system: .system(size: size, weight: weight)
        case .rounded: .system(size: size, weight: weight, design: .rounded)
        case .serif: .system(size: size, weight: weight, design: .serif)
        case .monospaced: .system(size: size, weight: weight, design: .monospaced)
        }
    }
}
