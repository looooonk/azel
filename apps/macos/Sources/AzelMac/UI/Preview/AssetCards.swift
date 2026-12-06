import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct AssetImage: View {
    let asset: TranscriptAsset
    let cwd: String
    let pixels: Int
    var contentMode: ContentMode = .fit
    @State private var bitmap: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let url = asset.destination(cwd: cwd), !url.isFileURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().aspectRatio(contentMode: contentMode) }
                    else { placeholder(unavailable: phase.error != nil) }
                }
            } else if let bitmap {
                Image(decorative: bitmap, scale: 1).resizable().aspectRatio(contentMode: contentMode)
            } else { placeholder(unavailable: failed) }
        }.task(id: "\(asset.id)|\(cwd)|\(pixels)") {
            let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                let source: CGImageSource?
                if let bytes = asset.bytes {
                    source = CGImageSourceCreateWithData(bytes as CFData, nil)
                } else if let url = asset.destination(cwd: cwd), url.isFileURL {
                    source = CGImageSourceCreateWithURL(url as CFURL, nil)
                } else { return nil }
                guard let source else { return nil }
                var maxDimension = CGFloat(min(4096, max(120, pixels)))
                if contentMode == .fill,
                   let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let width = metadata[kCGImagePropertyPixelWidth] as? CGFloat,
                   let height = metadata[kCGImagePropertyPixelHeight] as? CGFloat, min(width, height) > 0 {
                    // A square crop of a wide screenshot needs enough pixels on its short side.
                    maxDimension = min(4096, maxDimension * max(width, height) / min(width, height))
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Int(ceil(maxDimension)),
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            bitmap = thumbnail; failed = thumbnail == nil
        }
    }

    @ViewBuilder private func placeholder(unavailable: Bool) -> some View {
        if unavailable {
            VStack(spacing: 5) {
                Image(systemName: "photo.badge.exclamationmark")
                if pixels > 300 { Text("Image unavailable").font(DesktopFont.callout) }
            }.foregroundStyle(.secondary)
        } else {
            // Fill the frame the image will take, so it doesn't grow into place when decoded.
            Skeleton { SkeletonBar(height: nil, radius: 7) }
                .accessibilityElement(children: .ignore).accessibilityLabel("Loading image")
        }
    }
}

struct AssetCards: View {
    let assets: [TranscriptAsset]
    let cwd: String
    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.openTranscriptImages) private var openImages

    var body: some View {
        let images = assets.filter { $0.isImage(cwd: cwd) }
        VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(images) { asset in
                            Button {
                                if let index = images.firstIndex(where: { $0.id == asset.id }) {
                                    openImages?(TranscriptImageGroup(assets: images, cwd: cwd, index: index))
                                }
                            } label: {
                                AssetImage(asset: asset, cwd: cwd, pixels: 270)
                                    .frame(width: 122, height: 82)
                                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 7))
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelColor.line) }
                            }.buttonStyle(.plain)
                            .accessibilityLabel(asset.title.isEmpty ? "Open image" : asset.title)
                        }
                    }
                }.scrollIndicators(.hidden).frame(height: 82)
            }
            ForEach(assets.filter { !$0.isImage(cwd: cwd) }) { asset in
                if let url = asset.destination(cwd: cwd) {
                    HStack(spacing: 9) {
                        Button { show(asset) } label: {
                            HStack(spacing: 9) {
                                Image(nsImage: icon(url)).resizable().scaledToFit().frame(width: 28, height: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(asset.title.isEmpty ? (url.isFileURL ? url.lastPathComponent : url.absoluteString) : asset.title)
                                        .lineLimit(1).truncationMode(.tail)
                                    Text(subtitle(url)).foregroundStyle(.secondary).font(DesktopFont.caption)
                                }
                                Spacer(minLength: 3)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        PreviewOpenMenu(url: url, primary: { show(asset) })
                    }
                    .font(DesktopFont.callout).padding(10)
                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
                }
            }
        }
    }

    private func show(_ asset: TranscriptAsset) {
        guard let url = asset.destination(cwd: cwd) else { return }
        if url.isFileURL { openFile(PreviewFile(url: url)) }
        else { NSWorkspace.shared.open(url) }
    }

    private func icon(_ url: URL) -> NSImage {
        if url.isFileURL { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSImage(systemSymbolName: "link", accessibilityDescription: nil) ?? NSImage()
    }

    private func subtitle(_ url: URL) -> String {
        if url.isFileURL { return UTType(filenameExtension: url.pathExtension)?.localizedDescription ?? "File" }
        return TranscriptAsset.webLabel(url)
    }
}
