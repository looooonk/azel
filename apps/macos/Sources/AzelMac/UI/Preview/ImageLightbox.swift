import AppKit
import SwiftUI

struct TranscriptImageGroup: Identifiable {
    let id = UUID()
    var assets: [TranscriptAsset]
    let cwd: String
    var index: Int

    struct Snapshot {
        let url: URL
        let data: Data
    }
    var snapshots: [Int: Snapshot] = [:]

    func bytes(at index: Int) -> Data? {
        let asset = assets[index]
        if let snapshot = snapshots[index], snapshot.url == asset.destination(cwd: cwd) {
            return snapshot.data
        }
        return asset.bytes
    }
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
                ImageLightbox(group: group) { self.group = nil }.id(group.id).popupHost().workspaceEscapeHost().hintHost()
            }
        }
    }
}

private struct ImageLightbox: View {
    let group: TranscriptImageGroup
    let dismiss: () -> Void
    @State private var index: Int
    @State private var zoom = ImageZoom()
    private struct Page: Equatable {
        let index: Int
        let pixels: Int
    }

    private struct Display {
        let page: Page
        let image: AssetImage.Decoded?
        let original: ImageOriginal?
    }

    @State private var displayed: Display?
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
                let url = image.destination(cwd: group.cwd)
                let pixels = min(4096, max(120, Int(max(area.width, area.height) * 2 * zoom.scale)))
                let request = Page(index: index, pixels: url?.isFileURL == false ? 4096 : pixels)
                let natural = displayed?.image?.size ?? area
                let fit = min(1, area.width / max(1, natural.width), area.height / max(1, natural.height))
                Group {
                    if let decoded = displayed?.image {
                        ZoomableImage(bitmap: decoded.bitmap, size: CGSize(width: natural.width * fit, height: natural.height * fit),
                                      zoom: zoom, onClickOutside: dismiss)
                            .modifier(ImageActions(original: displayed?.original, error: $error, covers: zoom.covers,
                                                   onDismiss: { focused = true }))
                    } else if displayed != nil {
                        Label("Image unavailable", systemImage: "photo.badge.exclamationmark")
                    } else {
                        ActivityOrbit()
                    }
                }
                .frame(width: available.size.width, height: available.size.height)
                .task(id: request) { await load(request, url: url) }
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
                        icon("Save image", "arrow.down.to.line") { displayed?.original?.save(error: $error) }
                            .disabled(displayed?.original == nil)
                        icon("Close image", "xmark", action: dismiss)
                    }
                    Spacer()
                    HStack(spacing: 7) {
                        icon("Zoom out", "minus") { zoom.step(-1) }
                        Button("\(Int((zoom.scale * 100).rounded()))%") { zoom.set(1) }.buttonStyle(.plain).monospacedDigit()
                        icon("Zoom in", "plus") { zoom.step(1) }
                    }.padding(2).background(Color(white: 0.08), in: Capsule())
                }.padding(16)
            }
            .foregroundStyle(.white).font(DesktopFont.callout)
            .focusable().focused($focused).focusEffectDisabled()
            .onAppear { focused = true }
            .onKeyPress(.escape) { dismiss(); return .handled }
            .onKeyPress(.leftArrow) { page(-1); return .handled }
            .onKeyPress(.rightArrow) { page(1); return .handled }
            .onKeyPress("+") { zoom.step(1); return .handled }
            .onKeyPress("-") { zoom.step(-1); return .handled }
            .azelError("Image action failed", message: $error)
        }
        .ignoresSafeArea()
    }

    // Publish the bitmap and its orientation-correct frame together. Keep the last
    // page on screen during decoding, even when arrow presses outrun the decoder.
    private func load(_ page: Page, url: URL?) async {
        guard page != displayed?.page else { return }
        if displayed?.page.index == page.index {
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
        }
        let bytes = displayed?.page.index == page.index ? displayed?.original?.data : group.bytes(at: page.index)
        let worker = Task.detached(priority: .userInitiated) {
            var data = bytes
            if data == nil, let url {
                if url.isFileURL {
                    data = try? Data(contentsOf: url)
                } else if let (download, response) = try? await URLSession.shared.data(from: url),
                          let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    data = download
                }
            }
            guard let data else { return Display(page: page, image: nil, original: nil) }
            let image = AssetImage.Request(bytes: data, url: url, pixels: page.pixels, fill: false).decode()
            return Display(page: page, image: image, original: ImageOriginal(data: data, url: url))
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        if !Task.isCancelled { displayed = result }
    }

    private func page(_ direction: Int) {
        let next = index + direction
        guard group.assets.indices.contains(next) else { return }
        index = next
        zoom.set(1)
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 30, height: 30).background(Color(white: 0.10), in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(title).azelHelp(title)
    }
}
