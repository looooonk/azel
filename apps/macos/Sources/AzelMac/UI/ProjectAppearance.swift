import AppKit
import SwiftUI

struct ProjectIcon: Identifiable {
    let id: String
    let title: String
    let symbol: String

    private init(_ id: String, _ title: String, _ symbol: String) {
        self.id = id
        self.title = title
        self.symbol = symbol
    }

    static let choices: [Self] = [
        .init("folder", "Folder", "folder"), .init("coin", "Money", "dollarsign.circle"),
        .init("book", "Book", "book.closed"), .init("graduation-cap", "Graduation cap", "graduationcap"),
        .init("pencil", "Pencil", "pencil"), .init("pen-nib", "Pen nib", "pencil.tip"),
        .init("function", "Code", "curlybraces"), .init("terminal", "Terminal", "terminal"),
        .init("music", "Music", "music.note"), .init("popcorn", "Popcorn", "popcorn"),
        .init("design", "Design tools", "pencil.and.ruler"), .init("palette", "Paint palette", "paintpalette"),
        .init("stethoscope", "Stethoscope", "stethoscope"), .init("medical", "Medical", "staroflife"),
        .init("lotus", "Lotus", "camera.macro"), .init("briefcase", "Briefcase", "briefcase"),
        .init("chart", "Bar chart", "chart.bar"), .init("kettlebell", "Kettlebell", "scalemass"),
        .init("dumbbell", "Dumbbell", "dumbbell"), .init("notebook", "Notebook", "note.text"),
        .init("scales", "Scales", "scales"), .init("desk-globe", "Desk globe", "globe.desk"),
        .init("airplane", "Airplane", "airplane"), .init("globe", "Globe", "globe"),
        .init("wrench", "Wrench", "wrench.adjustable"), .init("paw", "Paw", "pawprint"),
        .init("flask", "Flask", "flask"), .init("brain", "Brain", "brain"),
        .init("heart", "Heart", "heart"), .init("plant", "Potted plant", "plant"),
    ]

    static func canonicalID(_ value: String) -> String {
        if let icon = choices.first(where: { $0.id == value || $0.symbol == value }) { return icon.id }
        // Previously the desktop editor saved SF Symbol names directly.
        return value
    }
}

struct ProjectIconMark: View {
    let icon: String
    var size: CGFloat = 15

    var body: some View {
        Group {
            if icon.hasPrefix("emoji:") {
                Text(String(icon.dropFirst(5))).font(.system(size: size)).fixedSize()
            } else if let path = Self.outlines[icon] {
                GeometryReader { proxy in
                    path.applying(CGAffineTransform(scaleX: proxy.size.width / 24, y: proxy.size.height / 24))
                        .stroke(style: StrokeStyle(lineWidth: size / 12.5, lineCap: .round, lineJoin: .round))
                }
            } else {
                let symbol = ProjectIcon.choices.first(where: { $0.id == icon })?.symbol ?? icon
                Image(systemName: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? "folder" : symbol)
                    .font(.system(size: size, weight: .regular))
            }
        }.frame(width: size + 1, height: size + 1).accessibilityHidden(true)
    }

    // A few reference icons have no matching outline in SF Symbols on macOS 14.
    private static let outlines: [String: Path] = [
        "kettlebell": Path { path in
            path.addRoundedRect(in: CGRect(x: 5, y: 2, width: 14, height: 9), cornerSize: CGSize(width: 4, height: 4))
            path.addRoundedRect(in: CGRect(x: 4, y: 9, width: 16, height: 13), cornerSize: CGSize(width: 6, height: 6))
        },
        "pen-nib": Path { path in
            path.move(to: CGPoint(x: 3, y: 21))
            path.addLine(to: CGPoint(x: 5, y: 9))
            path.addLine(to: CGPoint(x: 15, y: 3))
            path.addLine(to: CGPoint(x: 21, y: 9))
            path.addLine(to: CGPoint(x: 15, y: 19))
            path.closeSubpath()
            path.move(to: CGPoint(x: 3, y: 21))
            path.addLine(to: CGPoint(x: 10, y: 14))
            path.addEllipse(in: CGRect(x: 10, y: 11, width: 3, height: 3))
        },
        "scales": Path { path in
            path.move(to: CGPoint(x: 12, y: 3)); path.addLine(to: CGPoint(x: 12, y: 20))
            path.move(to: CGPoint(x: 7, y: 21)); path.addLine(to: CGPoint(x: 17, y: 21))
            path.move(to: CGPoint(x: 3, y: 6)); path.addLine(to: CGPoint(x: 21, y: 6))
            for x in [CGFloat(5), 19] {
                path.move(to: CGPoint(x: x, y: 7)); path.addLine(to: CGPoint(x: x - 3.5, y: 14))
                path.addQuadCurve(to: CGPoint(x: x + 3.5, y: 14), control: CGPoint(x: x, y: 20))
                path.closeSubpath()
            }
        },
        "plant": Path { path in
            path.addRoundedRect(in: CGRect(x: 3, y: 10, width: 18, height: 4), cornerSize: CGSize(width: 1, height: 1))
            path.move(to: CGPoint(x: 5, y: 14)); path.addLine(to: CGPoint(x: 7, y: 21))
            path.addLine(to: CGPoint(x: 17, y: 21)); path.addLine(to: CGPoint(x: 19, y: 14))
            path.move(to: CGPoint(x: 12, y: 10))
            path.addQuadCurve(to: CGPoint(x: 5, y: 3), control: CGPoint(x: 6, y: 10))
            path.addQuadCurve(to: CGPoint(x: 12, y: 10), control: CGPoint(x: 12, y: 3))
            path.addQuadCurve(to: CGPoint(x: 19, y: 3), control: CGPoint(x: 12, y: 3))
            path.addQuadCurve(to: CGPoint(x: 12, y: 10), control: CGPoint(x: 19, y: 10))
        },
        "lotus": Path { path in
            path.move(to: CGPoint(x: 12, y: 19))
            path.addQuadCurve(to: CGPoint(x: 12, y: 4), control: CGPoint(x: 4, y: 12))
            path.addQuadCurve(to: CGPoint(x: 12, y: 19), control: CGPoint(x: 20, y: 12))
            for x in [CGFloat(2), 22] {
                path.move(to: CGPoint(x: 12, y: 19))
                path.addQuadCurve(to: CGPoint(x: x, y: 7), control: CGPoint(x: x, y: 20))
                path.addQuadCurve(to: CGPoint(x: (x + 12) / 2, y: 10), control: CGPoint(x: x + (12 - x) / 3, y: 7))
            }
        },
    ]
}

enum ProjectPalette {
    // Muted swatches brighten on dark backgrounds and deepen on light ones.
    static let swatches: [(name: String, rgb: UInt32)] = [
        ("red", 0xD8878C), ("orange", 0xD79F77), ("amber", 0xCDB07C), ("yellow", 0xCAC087),
        ("lime", 0xADC38F), ("green", 0x89B79A), ("mint", 0x8FC8B3), ("teal", 0x80B9B5),
        ("cyan", 0x87BBCB), ("blue", 0x88AEE1), ("indigo", 0x9DA5DB), ("purple", 0xB59CD9),
        ("magenta", 0xCB99CB), ("pink", 0xD8A2BA), ("gray", 0xA4AAB6),
    ]

    static func color(_ name: String) -> Color {
        if name.hasPrefix("#"), let custom = RGB(hex: name) { return custom.color }
        let aliases = ["violet": "purple", "lavender": "purple", "grey": "gray", "coral": "red"]
        let key = name.lowercased()
        let rgb = swatches.first { $0.name == (aliases[key] ?? key) }?.rgb ?? 0x9DA5DB
        return Color(nsColor: NSColor(name: nil) { appearance in
            let factor: CGFloat = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 1 : 0.66
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255 * factor,
                           green: CGFloat((rgb >> 8) & 255) / 255 * factor,
                           blue: CGFloat(rgb & 255) / 255 * factor, alpha: 1)
        })
    }
}

struct ProjectAppearancePicker: View {
    @Binding var icon: String
    @Binding var color: String

    private enum Tab { case emoji, icons, color }
    @State private var selection = Tab.icons
    // Re-seed the plane on typed changes only. A drag to gray must retain its hue.
    @State private var typedColor = ""
    @State private var query = ""
    @Environment(\.desktopMotion) private var motion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 3) {
                tab("Emoji", selected: selection == .emoji) { selection = .emoji; query = "" }
                tab("Icons", selected: selection == .icons) { selection = .icons; query = "" }
                tab("Color", selected: selection == .color) { selection = .color }
                Spacer()
                tab("Clear", selected: false) { icon = "folder"; color = "gray"; selection = .icons; query = "" }
            }
            let hex = RGB(NSColor(ProjectPalette.color(color))).hex
            HStack(spacing: 7) {
                if selection == .color {
                    ProjectIconMark(icon: icon).foregroundStyle(ProjectPalette.color(color))
                    Text("Custom color")
                    Spacer()
                } else {
                    TextField(selection == .emoji ? "Search emojis" : "Search icons", text: $query).textFieldStyle(.plain)
                        .padding(.horizontal, 8).frame(height: 28)
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelColor.line).allowsHitTesting(false) }
                }
                if selection != .emoji {
                    HexColorField(showPicker: { selection = .color }, label: "Project color", hex: hex) {
                        color = $0
                        typedColor = $0
                    }.font(DesktopFont.font(size: 12))
                }
            }
            switch selection {
            case .emoji:
                ProjectEmojiPicker(icon: $icon, query: query)
            case .color:
                ColorPlane(hex: hex) { color = $0 }.id(typedColor)
                    .frame(maxWidth: .infinity)
            case .icons:
                HStack(spacing: 0) {
                    ForEach(["gray", "red", "orange", "yellow", "green", "blue", "purple", "pink"], id: \.self) { swatch in
                        Button { color = swatch } label: {
                            Circle().fill(ProjectPalette.color(swatch)).frame(width: 19, height: 19)
                                .padding(3)
                                .overlay { if color == swatch { Circle().strokeBorder(PanelColor.line, lineWidth: 2) } }
                                .frame(maxWidth: .infinity, minHeight: 28)
                        }.buttonStyle(HoverButtonStyle()).accessibilityLabel(swatch.capitalized)
                        .accessibilityAddTraits(color == swatch ? .isSelected : [])
                    }
                }
                let choices = ProjectIcon.choices.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 8), spacing: 3) {
                    ForEach(choices) { choice in
                        Button { icon = choice.id } label: {
                            ProjectIconMark(icon: choice.id).foregroundStyle(ProjectPalette.color(color))
                                .frame(maxWidth: .infinity, minHeight: 28)
                        }.buttonStyle(HoverButtonStyle(active: icon == choice.id))
                            .accessibilityLabel(choice.title)
                            .accessibilityAddTraits(icon == choice.id ? .isSelected : []).azelHelp(choice.title)
                    }
                }
                if choices.isEmpty { Text("No matching icons").font(DesktopFont.caption).foregroundStyle(.secondary).padding(6) }
            }
        }.padding(9).frame(width: 314)
            .animation(motion, value: selection)
            .onAppear { selection = icon.hasPrefix("emoji:") ? .emoji : .icons }
    }

    private func tab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).padding(.horizontal, 8).frame(height: 23) }
            .buttonStyle(HoverButtonStyle(active: selected))
    }
}
