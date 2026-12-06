import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ComposerImage: Identifiable {
    let id = UUID()
    let data: Data
    let mediaType: String
    let thumbnail: CGImage

    var input: JSONObject {
        ["type": "image", "url": "data:\(mediaType);base64," + data.base64EncodedString()]
    }

    var asset: TranscriptAsset {
        TranscriptAsset(address: id.uuidString, title: "Pasted image", mime: mediaType, bytes: data)
    }

    /// Each pasteboard item can advertise several encodings of the same image.
    /// Pick one per item, retaining the paste order and intentional duplicates.
    static func read(_ pasteboard: NSPasteboard) -> [Self] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            if let path = item.string(forType: .fileURL), let url = URL(string: path),
               url.isFileURL, PreviewFile.isImage(url), let data = try? Data(contentsOf: url),
               let image = Self(data) { return image }
            for type in [.png, NSPasteboard.PasteboardType("public.jpeg"), .tiff] + item.types {
                guard UTType(type.rawValue)?.conforms(to: .image) == true,
                      let data = item.data(forType: type), let image = Self(data) else { continue }
                return image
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
              ] as CFDictionary) else { return nil }
        self.thumbnail = thumbnail
        if [.png, .jpeg, .gif, .webP].contains(type), let mime = type.preferredMIMEType {
            data = bytes
            mediaType = mime
        } else {
            // Screenshots and copied selections frequently arrive as TIFF.
            let png = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImageFromSource(destination, source, 0, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            data = png as Data
            mediaType = "image/png"
        }
    }
}
