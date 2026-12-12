import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct TranscriptImageGroup {
    var assets: [TranscriptAsset]
    let cwd: String
    var index: Int
}

private struct OpenImageGroup: EnvironmentKey {
    static let defaultValue: ((TranscriptImageGroup) -> Void)? = nil
}

extension EnvironmentValues {
    var openTranscriptImages: ((TranscriptImageGroup) -> Void)? {
        get { self[OpenImageGroup.self] }
        set { self[OpenImageGroup.self] = newValue }
    }
}

extension View {
    func transcriptImageLightbox() -> some View { modifier(ImageLightboxHost()) }
}

private struct ImageLightboxHost: ViewModifier {
    @State private var group: TranscriptImageGroup?
    func body(content: Content) -> some View {
        ZStack {
            content.environment(\.openTranscriptImages, { group = $0 })
                .disabled(group != nil)
                .accessibilityHidden(group != nil)
            if let group {
                // The lightbox covers the workspace's hint host, so it hosts its own control tooltips.
                ImageLightbox(group: group) { self.group = nil }.id(group.assets[group.index].id).hintHost()
            }
        }
    }
}

private struct ImageLightbox: View {
    let group: TranscriptImageGroup
    let dismiss: () -> Void
    @State private var index: Int
    @State private var zoom = 1.0
    @State private var imageSize: CGSize?
    @State private var error: String?
    @FocusState private var focused: Bool

    init(group: TranscriptImageGroup, dismiss: @escaping () -> Void) {
        self.group = group
        self.dismiss = dismiss
        _index = State(initialValue: group.index)
    }

    private var image: TranscriptAsset { group.assets[index] }
    var body: some View {
        GeometryReader { available in
            ZStack {
                Color.black.opacity(0.85).onTapGesture { dismiss() }
                let area = CGSize(width: max(1, available.size.width - 96), height: max(1, available.size.height - 90))
                let natural = imageSize ?? area
                let fit = min(1, area.width / max(1, natural.width), area.height / max(1, natural.height))
                ScrollView([.horizontal, .vertical]) {
                    AssetImage(asset: image, cwd: group.cwd, pixels: Int(max(area.width, area.height) * 2 * zoom))
                        .frame(width: natural.width * fit * zoom, height: natural.height * fit * zoom)
                        .frame(minWidth: available.size.width, minHeight: available.size.height)
                }.scrollIndicators(.hidden)
                    .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                        let imageWidth = natural.width * fit * zoom, imageHeight = natural.height * fit * zoom
                        let visible = CGRect(x: (available.size.width - imageWidth) / 2,
                                             y: (available.size.height - imageHeight) / 2,
                                             width: imageWidth, height: imageHeight)
                        if !visible.contains(tap.location) { dismiss() }
                    })
                if group.assets.count > 1 {
                    HStack {
                        if index > 0 { icon("Previous image", "arrow.left") { page(-1) } }
                        Spacer()
                        if index + 1 < group.assets.count { icon("Next image", "arrow.right") { page(1) } }
                    }.padding(.horizontal, 18)
                }
                VStack {
                    HStack {
                        Spacer()
                        icon("Save image", "arrow.down.to.line") { save() }
                        icon("Close image", "xmark", action: dismiss)
                    }
                    Spacer()
                    HStack(spacing: 7) {
                        icon("Zoom out", "minus") { adjust(-1) }
                        Button("\(Int((zoom * 100).rounded()))%") { zoom = 1 }.buttonStyle(.plain).monospacedDigit()
                        icon("Zoom in", "plus") { adjust(1) }
                    }.padding(2).background(Color(white: 0.08), in: Capsule())
                }.padding(16)
            }
            .foregroundStyle(.white).font(DesktopFont.callout)
            .focusable().focused($focused).focusEffectDisabled()
            .onAppear { focused = true }
            .onKeyPress(.escape) { dismiss(); return .handled }
            .onKeyPress(.leftArrow) { page(-1); return .handled }
            .onKeyPress(.rightArrow) { page(1); return .handled }
            .onKeyPress("+") { adjust(1); return .handled }
            .onKeyPress("-") { adjust(-1); return .handled }
            .task(id: index) {
                let image = image
                let size = await Task.detached(priority: .userInitiated) { () -> CGSize? in
                    let source: CGImageSource?
                    if let data = image.bytes { source = CGImageSourceCreateWithData(data as CFData, nil) }
                    else if let url = image.destination(cwd: group.cwd), url.isFileURL { source = CGImageSourceCreateWithURL(url as CFURL, nil) }
                    else { return nil }
                    guard let source, let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                          let width = info[kCGImagePropertyPixelWidth] as? CGFloat, let height = info[kCGImagePropertyPixelHeight] as? CGFloat else {
                        return SVGImage(bytes: image.bytes, url: image.destination(cwd: group.cwd))?.size
                    }
                    let rotated = (info[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
                    return rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
                }.value
                if !Task.isCancelled { imageSize = size }
            }
            .alert("Could not save image", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
        .ignoresSafeArea()
    }

    private func page(_ direction: Int) {
        let next = index + direction
        guard group.assets.indices.contains(next) else { return }
        index = next
        imageSize = nil; zoom = 1
    }

    private func adjust(_ direction: Int) {
        // At the 200% boundary the next step up is 300%, the next down 175%.
        let largeStep = direction > 0 ? zoom >= 2 : zoom > 2
        zoom = min(8, max(0.25, zoom + (largeStep ? 1 : 0.25) * Double(direction)))
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 30, height: 30).background(Color(white: 0.10), in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(title).azelHelp(title)
    }

    private func save() {
        let asset = image, url = image.destination(cwd: group.cwd)
        let panel = NSSavePanel()
        if let url { panel.nameFieldStringValue = url.lastPathComponent }
        else if let data = asset.bytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
                let type = CGImageSourceGetType(source), let ext = UTType(type as String)?.preferredFilenameExtension {
            panel.nameFieldStringValue = "Image." + ext
        } else if let data = asset.bytes, SVGImage.recognizes(data) {
            panel.nameFieldStringValue = "Image.svg"
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            do {
                let data: Data
                if let bytes = asset.bytes { data = bytes }
                else if let url, url.isFileURL { data = try await Task.detached { try Data(contentsOf: url) }.value }
                else if let url {
                    let response = try await URLSession.shared.data(from: url)
                    guard let http = response.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        throw DesktopError("The original image is unavailable.")
                    }
                    data = response.0
                }
                else { throw DesktopError("The original image is unavailable.") }
                try await Task.detached { try data.write(to: destination, options: .atomic) }.value
            } catch { self.error = error.localizedDescription }
        }
    }
}
