import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ComposerAttachment: Identifiable {
    private(set) var id = UUID()
    enum Content {
        case image(Data, String, CGImage)
        case preparing(ComposerImageImport)
        case file(URL, MediaKind)
    }

    enum MediaKind: String {
        case audio, video
        var symbol: String { self == .audio ? "waveform" : "film" }
    }

    let content: Content
    static let videoPrompt = "Inspect the attached video with [$Video Understanding](app://connector_openai_video_tool). Local file "

    var title: String {
        switch content {
        case .image, .preparing: return "Pasted image"
        case .file(let url, _): return url.lastPathComponent
        }
    }

    func input() throws -> JSONObject {
        switch content {
        case .preparing:
            throw DesktopError("The image hasn't finished loading.")
        case .image(let bytes, let mime, _):
            return ["type": "image", "url": "data:\(mime);base64," + bytes.base64EncodedString()]
        case .file(let url, .audio):
            return ["type": "localAudio", "path": url.path]
        case .file(let url, .video):
            let quoted = (try? JSONEncoder().encode(url.path)).map { String(decoding: $0, as: UTF8.self) } ?? url.path
            let text = Self.videoPrompt + quoted
            return ["type": "text", "text": text, "text_elements": [["byteRange": ["start": 0, "end": text.utf8.count],
                                                                        "placeholder": "[Video: \(title)]"]]]
        }
    }

    static func videoURL(_ block: JSONObject) -> URL? {
        guard let text = block["text"] as? String, text.hasPrefix(videoPrompt),
              let elements = block["text_elements"] as? [JSONObject], elements.count == 1,
              let path = try? JSONDecoder().decode(String.self, from: Data(text.dropFirst(videoPrompt.count).utf8)),
              path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        guard elements[0]["placeholder"] as? String == "[Video: \(url.lastPathComponent)]" else { return nil }
        return url
    }

    @MainActor var ready: Self? {
        guard case .preparing(let load) = content else { return self }
        return load.image.map(withID)
    }

    @MainActor func prepared() async throws -> Self {
        guard case .preparing(let load) = content else { return self }
        guard let image = await load.task.value else {
            throw DesktopError("Couldn’t load an attached image. Remove it or attach another copy.")
        }
        return withID(image)
    }

    private func withID(_ image: Self) -> Self {
        var image = image
        image.id = id
        return image
    }

    @MainActor var imageAsset: TranscriptAsset? {
        guard case .image(let data, let mime, _) = ready?.content else { return nil }
        return TranscriptAsset(address: id.uuidString, title: title, mime: mime, bytes: data)
    }

    @MainActor private init(importing source: ComposerImageImport.Source) {
        content = .preparing(ComposerImageImport(source))
    }

    @MainActor static func importing(_ url: URL) -> Self? {
        if url.isFileURL && PreviewFile.isImage(url) { return Self(importing: .file(url)) }
        return Self(url: url)
    }

    init?(url: URL) {
        guard url.isFileURL else { return nil }
        let kind: MediaKind
        switch url.pathExtension.lowercased() {
        case "mp4", "webm": kind = .video
        case "wav", "mp3", "m4a", "ogg": kind = .audio
        default:
            guard PreviewFile.isImage(url), let data = try? Data(contentsOf: url),
                  let image = Self(data) else { return nil }
            content = image.content
            return
        }
        content = .file(url.standardizedFileURL, kind)
    }

    /// Each pasteboard item can advertise several encodings of the same image.
    /// Pick one per item, retaining the paste order and intentional duplicates.
    @MainActor static func read(_ pasteboard: NSPasteboard) -> [Self] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            if let path = item.string(forType: .fileURL), let url = URL(string: path),
               let attachment = Self.importing(url) { return attachment }
            let preferred: [NSPasteboard.PasteboardType] = [.png, .init(UTType.jpeg.identifier), .tiff]
            var seen = Set<NSPasteboard.PasteboardType>()
            for type in preferred + item.types where seen.insert(type).inserted {
                guard UTType(type.rawValue)?.conforms(to: .image) == true,
                      let data = item.data(forType: type) else { continue }
                if type.rawValue == UTType.svg.identifier, SVGImage.recognizes(data) {
                    return Self(importing: .paste(data))
                }
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      CGImageSourceGetCount(source) > 0 else { continue }
                return Self(importing: .paste(data))
            }
            return nil
        }
    }

    init?(_ bytes: Data) {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 320
              ] as CFDictionary) else {
            guard let converted = SVGImage(bytes: bytes)?.attachment() else { return nil }
            content = converted
            return
        }
        if [.png, .jpeg, .gif, .webP].contains(type), let mime = type.preferredMIMEType {
            content = .image(bytes, mime, thumbnail)
        } else {
            // Screenshots and copied selections frequently arrive as TIFF.
            let png = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            content = .image(png as Data, "image/png", thumbnail)
        }
    }
}

@MainActor
extension DesktopStore {
    func addComposerFiles(_ urls: [URL]) {
        var paths: [String] = []
        for url in urls where url.isFileURL {
            if let attachment = ComposerAttachment.importing(url) { attachments.append(attachment) }
            else { paths.append(url.path) }
        }
        if !paths.isEmpty { draft += (draft.isEmpty ? "" : "\n") + paths.joined(separator: "\n") }
    }

    func validateMediaAttachments() -> Bool {
        for attachment in attachments {
            guard case .file(let url, let kind) = attachment.content else { continue }
            let modalities = models.first { $0.id == model }?.inputModalities ?? []
            guard harness == .codex, modalities.contains("audio"), kind == .audio || modalities.contains("image") else {
                notice = "Select a Codex model that supports this \(kind.rawValue) attachment."
                return false
            }
            let limit = kind == .video ? 512 * 1024 * 1024 : 50 * 1024 * 1024
            guard let info = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let size = info[.size] as? Int, size > 0, size <= limit else {
                notice = "Select a readable \(kind.rawValue) file within \(limit / 1024 / 1024) MiB."
                return false
            }
        }
        return true
    }
}
