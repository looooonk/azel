import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct AssetImage: View {
    let asset: TranscriptAsset
    let cwd: String
    let pixels: Int
    var contentMode: ContentMode = .fit
    var onSnapshot: ((TranscriptImageGroup.Snapshot?) -> Void)?
    @State private var loaded: Thumbnail?

    struct Decoded {
        let bitmap: CGImage
        let size: CGSize
    }

    struct Request: Equatable {
        let bytes: Data?
        let url: URL?
        let pixels: Int
        let fill: Bool

        func decode() -> Decoded? {
            guard !Task.isCancelled else { return nil }
            let source: CGImageSource?
            if let bytes { source = CGImageSourceCreateWithData(bytes as CFData, nil) }
            else if let url, url.isFileURL { source = CGImageSourceCreateWithURL(url as CFURL, nil) }
            else { return nil }
            guard let source, CGImageSourceGetType(source) != nil else {
                guard let svg = SVGImage(bytes: bytes, url: url),
                      let bitmap = svg.bitmap(pixels: CGFloat(pixels), fill: fill) else { return nil }
                return Decoded(bitmap: bitmap, size: svg.size)
            }
            var maxDimension = CGFloat(pixels)
            var size: CGSize?
            if let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = metadata[kCGImagePropertyPixelWidth] as? CGFloat,
               let height = metadata[kCGImagePropertyPixelHeight] as? CGFloat, min(width, height) > 0 {
                let rotated = (metadata[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
                size = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
                if fill {
                    // A square crop of a wide screenshot needs enough pixels on its short side.
                    maxDimension = min(4096, maxDimension * max(width, height) / min(width, height))
                }
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(ceil(maxDimension)),
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard !Task.isCancelled else { return nil }
            guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return Decoded(bitmap: bitmap, size: size ?? CGSize(width: bitmap.width, height: bitmap.height))
        }

        func sameSource(as other: Request?) -> Bool {
            guard let other else { return false }
            return url == other.url && bytes == other.bytes
        }
    }

    private struct Thumbnail {
        let request: Request
        let bitmap: CGImage?
    }

    var body: some View {
        let url = asset.destination(cwd: cwd)
        if let url, !url.isFileURL {
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().aspectRatio(contentMode: contentMode) }
                else { placeholder(unavailable: phase.error != nil) }
            }.id(url).onAppear { loaded = nil }
        } else {
            let request = Request(bytes: asset.bytes, url: url, pixels: min(4096, max(120, pixels)), fill: contentMode == .fill)
            let sameSource = request.sameSource(as: loaded?.request)
            // Give the first decode a stable identity during live resize.
            let key = sameSource ? request : Request(bytes: asset.bytes, url: url, pixels: 0, fill: request.fill)
            Group {
                if sameSource, let bitmap = loaded?.bitmap {
                    Image(decorative: bitmap, scale: 1).resizable().aspectRatio(contentMode: contentMode)
                } else { placeholder(unavailable: sameSource) }
            }.task(id: key) {
                guard request != loaded?.request else { return }
                // Keep the existing image sharp enough to resize with the
                // window. Decode its final dimensions once the drag pauses.
                if sameSource, loaded?.bitmap != nil {
                    do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                }
                let capture = onSnapshot != nil
                let worker = Task.detached(priority: .utility) { () -> (CGImage?, TranscriptImageGroup.Snapshot?) in
                    // Tools often overwrite a temporary screenshot. Decode the thumbnail from
                    // the exact bytes the gallery will open, even if the file changes later.
                    guard capture, let url, url.isFileURL else { return (request.decode()?.bitmap, nil) }
                    guard !Task.isCancelled,
                          let info = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]),
                          info.isRegularFile == true,
                          let data = try? Data(contentsOf: url),
                          let image = Request(bytes: data, url: url, pixels: request.pixels, fill: request.fill).decode() else {
                        return (nil, nil)
                    }
                    return (image.bitmap, .init(url: url, data: data))
                }
                let (bitmap, snapshot) = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled else { return }
                onSnapshot?(snapshot)
                loaded = Thumbnail(request: request, bitmap: bitmap)
            }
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
    @State private var snapshots: [Int: TranscriptImageGroup.Snapshot] = [:]

    var body: some View {
        let images = assets.filter { $0.isImage(cwd: cwd) }
        VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        // Key by occurrence because even a local path can be reused.
                        ForEach(images.indices, id: \.self) { index in
                            let asset = images[index]
                            Button {
                                openImages?(TranscriptImageGroup(assets: images, cwd: cwd, index: index, snapshots: snapshots))
                            } label: {
                                AssetImage(asset: asset, cwd: cwd, pixels: 270, onSnapshot: { snapshots[index] = $0 })
                                    .frame(width: 122, height: 82)
                                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 7))
                                    .clipShape(RoundedRectangle(cornerRadius: 7))
                                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(PanelColor.line) }
                            }.buttonStyle(.plain).linkPointer()
                            .accessibilityLabel(asset.title.isEmpty ? "Open image" : asset.title)
                        }
                    }
                }.scrollIndicators(.hidden).frame(height: 82)
            }
            let files = assets.filter { !$0.isImage(cwd: cwd) }
            ForEach(files.indices, id: \.self) { index in
                let asset = files[index]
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
                        }.buttonStyle(.plain).linkPointer()
                        PreviewOpenMenu(url: url, primary: { show(asset) })
                    }
                    .font(DesktopFont.callout).padding(10)
                    .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
                    .id(asset.id)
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
