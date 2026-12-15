import SwiftUI

private struct EmojiCategory: Identifiable {
    let title: String
    let symbol: String
    let items: [String]
    private var names: [String: String] = [:]
    var id: String { title }

    init(_ title: String, _ symbol: String, _ ranges: [ClosedRange<UInt32>]) {
        self.title = title
        self.symbol = symbol
        self.items = ranges.flatMap { range in
            range.compactMap { n in
                guard let scalar = Unicode.Scalar(n), scalar.properties.isEmoji,
                      !scalar.properties.isEmojiModifier, scalar.properties.name != nil else { return nil }
                return scalar.properties.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
            }
        }
    }

    private init(flags: [Locale.Region]) {
        title = "Flags"
        symbol = "flag"
        var flagsByName: [(emoji: String, name: String)] = []
        for region in flags {
            let code = region.identifier
            let letters = Array(code.utf8)
            guard letters.count == 2, letters.allSatisfy({ (65...90).contains($0) }),
                  let name = Locale.current.localizedString(forRegionCode: code) else { continue }
            let flag = letters.compactMap { Unicode.Scalar(UInt32($0) - 65 + 0x1F1E6) }.map(String.init).joined()
            flagsByName.append((flag, name))
        }
        items = flagsByName.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.emoji)
        names = Dictionary(uniqueKeysWithValues: flagsByName.map { ($0.emoji, $0.name) })
    }

    func matches(_ query: String) -> [String] {
        if query.isEmpty || title.localizedCaseInsensitiveContains(query) { return items }
        return items.filter { emoji in
            let name = names[emoji] ?? emoji.unicodeScalars.first?.properties.name ?? ""
            return emoji.contains(query) || name.localizedCaseInsensitiveContains(query)
        }
    }

    static let groups = [
        EmojiCategory("Smileys and emotion", "face.smiling", [0x1F600...0x1F64F, 0x1F910...0x1F92F, 0x1FAE0...0x1FAE9]),
        EmojiCategory("People and body", "hand.wave", [0x1F440...0x1F450, 0x1F466...0x1F487, 0x1F590...0x1F596, 0x1FAC0...0x1FAC6]),
        EmojiCategory("Animals and nature", "pawprint", [0x1F330...0x1F343, 0x1F400...0x1F43F, 0x1F980...0x1F9AF]),
        EmojiCategory("Food and drink", "fork.knife", [0x1F344...0x1F37F, 0x1F950...0x1F96F]),
        EmojiCategory("Travel and places", "car", [0x1F680...0x1F6FF, 0x1F3D4...0x1F3F0, 0x1F300...0x1F320]),
        EmojiCategory("Activities", "soccerball", [0x1F380...0x1F3D3]),
        EmojiCategory("Objects", "lightbulb", [0x1F4A0...0x1F53D, 0x1F9E0...0x1F9FF, 0x1FA70...0x1FAAF]),
        EmojiCategory("Symbols", "heart", [0x2600...0x27BF, 0x1F49B...0x1F49F]),
        EmojiCategory(flags: Locale.Region.isoRegions),
    ]
}

struct ProjectEmojiPicker: View {
    @Binding var icon: String
    let query: String
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 8)
    private let suggested = ["😄", "👍", "❤️", "🎉", "🚀", "👀", "🙏", "🔥"]

    var body: some View {
        let matches = EmojiCategory.groups.map { ($0, $0.matches(query)) }.filter { !$0.1.isEmpty }
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 0) {
                    ForEach(EmojiCategory.groups) { group in
                        Button { scroll.scrollTo(group.id, anchor: .top) } label: {
                            Image(systemName: group.symbol).font(.system(size: 12)).frame(maxWidth: .infinity, minHeight: 23)
                        }.buttonStyle(HoverButtonStyle()).accessibilityLabel(group.title)
                    }
                }
                PopupScrollView(limit: 200) {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        if query.isEmpty { grid("Suggested", items: suggested) }
                        ForEach(matches, id: \.0.id) { group, items in
                            grid(group.title, items: items).id(group.id)
                        }
                        if matches.isEmpty {
                            Text("No matching emoji").foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 8)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private func grid(_ name: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(DesktopFont.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(items, id: \.self) { emoji in
                    Button { icon = "emoji:" + emoji } label: {
                        Text(emoji).font(.system(size: 19)).frame(maxWidth: .infinity, minHeight: 28)
                    }.buttonStyle(HoverButtonStyle(active: icon == "emoji:" + emoji))
                }
            }
        }
    }
}
