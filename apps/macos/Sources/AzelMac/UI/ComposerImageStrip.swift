import SwiftUI

struct ComposerImageStrip: View {
    static let side: CGFloat = 122
    var sideLength: CGFloat = Self.side
    @Environment(DesktopStore.self) private var store
    @Environment(\.openTranscriptImages) private var open
    @Environment(\.desktopMotion) private var motion
    @State private var hovered: UUID?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(store.attachments.enumerated()), id: \.element.id) { index, attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            switch attachment.ready?.content ?? attachment.content {
                            case .preparing(let load):
                                Image(systemName: load.failed ? "photo.badge.exclamationmark" : "photo")
                                    .font(.title2).foregroundStyle(.secondary)
                                    .frame(width: sideLength, height: sideLength)
                                    .background(PanelColor.raised)
                                    .accessibilityLabel(load.failed ? "Image unavailable" : "Loading image")
                            case .image(_, _, let thumbnail):
                                Button {
                                    let assets = store.attachments.compactMap(\.imageAsset)
                                    if let position = assets.firstIndex(where: { $0.id == attachment.id.uuidString }) {
                                        open?(TranscriptImageGroup(assets: assets, cwd: store.cwd, index: position))
                                    }
                                } label: {
                                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                                        .frame(width: sideLength, height: sideLength)
                                }.buttonStyle(.plain).linkPointer().accessibilityLabel("Open image \(index + 1)")
                            case .file(_, let kind):
                                VStack(spacing: 8) {
                                    Image(systemName: kind.symbol).font(.title2)
                                    if sideLength >= 80 { Text(attachment.title).font(DesktopFont.caption).lineLimit(2).truncationMode(.middle) }
                                }.padding(6).frame(width: sideLength, height: sideLength)
                                    .background(PanelColor.raised).azelHelp(attachment.title)
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 9))
                            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(PanelColor.line) }
                        Button {
                            store.attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(PanelColor.canvas).frame(width: 16, height: 16)
                                .background(PanelColor.ink, in: Circle())
                        }.buttonStyle(.plain).padding(3)
                            .opacity(hovered == attachment.id ? 1 : 0)
                            .accessibilityLabel(attachment.imageAsset == nil ? "Remove \(attachment.title)" : "Remove image \(index + 1)")
                    }
                    .onHover { inside in
                        if inside { hovered = attachment.id } else if hovered == attachment.id { hovered = nil }
                    }
                    .animation(motion, value: hovered == attachment.id)
                    .accessibilityAction(named: "Remove attachment") { store.attachments.removeAll { $0.id == attachment.id } }
                }
            }.padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .frame(height: sideLength)
    }
}
