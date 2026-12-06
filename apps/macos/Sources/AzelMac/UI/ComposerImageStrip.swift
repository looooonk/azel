import SwiftUI

struct ComposerImageStrip: View {
    static let side: CGFloat = 122
    @EnvironmentObject private var store: DesktopStore
    @Environment(\.openTranscriptImages) private var open
    @Environment(\.desktopMotion) private var motion
    @State private var hovered: UUID?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(store.images.enumerated()), id: \.element.id) { index, image in
                    ZStack(alignment: .topTrailing) {
                        Button {
                            open?(TranscriptImageGroup(assets: store.images.map(\.asset), cwd: store.cwd, index: index))
                        } label: {
                            Image(decorative: image.thumbnail, scale: 1).resizable().scaledToFill()
                                .frame(width: Self.side, height: Self.side)
                                .overlay { if hovered == image.id { Color.white.opacity(0.09) } }
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelColor.line) }
                        }.buttonStyle(.plain).accessibilityLabel("Open image \(index + 1)")
                        Button {
                            store.images.removeAll { $0.id == image.id }
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(PanelColor.canvas).frame(width: 16, height: 16)
                                .background(PanelColor.ink, in: Circle())
                        }.buttonStyle(.plain).padding(3)
                            .opacity(hovered == image.id ? 1 : 0)
                            .accessibilityLabel("Remove image \(index + 1)")
                    }
                    .onHover { inside in
                        if inside { hovered = image.id } else if hovered == image.id { hovered = nil }
                    }
                    .animation(motion, value: hovered == image.id)
                    .accessibilityAction(named: "Remove image") { store.images.removeAll { $0.id == image.id } }
                }
            }.padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .frame(height: Self.side)
    }
}
