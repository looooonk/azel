import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Image I/O cannot read SVG on all supported systems. Use the native
/// vector representation only after its decoder has recognized the bytes.
struct SVGImage {
    private let image: NSImage
    let size: CGSize

    static func recognizes(_ data: Data) -> Bool {
        NSImageRep.registeredClasses.contains {
            $0.imageTypes.contains(UTType.svg.identifier) && $0.canInit(with: data)
        }
    }

    init?(bytes: Data?, url: URL? = nil) {
        let data: Data
        if let bytes {
            data = bytes
        } else {
            guard let url, url.isFileURL, url.pathExtension.lowercased() == "svg",
                  let file = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            data = file
        }
        guard Self.recognizes(data), let image = NSImage(data: data) else { return nil }
        let size = image.size
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) > 0 else { return nil }
        image.cacheMode = .never
        self.image = image
        self.size = size
    }

    /// Ask for the destination dimensions directly. A diagram can declare
    /// a canvas thousands of times larger than the thumbnail.
    func bitmap(pixels: CGFloat, fill: Bool = false) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let longest = max(size.width, size.height)
        let shortest = min(size.width, size.height)
        let limit = min(4096, fill ? pixels * (longest / shortest) : pixels)
        let width = max(1, (size.width / longest * limit).rounded())
        let height = max(1, (size.height / longest * limit).rounded())
        // A nil graphics context can use the screen's backing scale and double
        // both dimensions. Draw at one pixel per point, including on Retina.
        guard let bitmap = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        return bitmap.makeImage()
    }

    /// Send a PNG to harnesses that do not accept SVG input.
    func attachment() -> ComposerAttachment.Content? {
        let target = max(1024, size.width, size.height)
        let png = NSMutableData()
        guard let thumbnail = bitmap(pixels: 320), let full = bitmap(pixels: target),
              let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, full, nil)
        guard CGImageDestinationFinalize(output) else { return nil }
        return .image(png as Data, "image/png", thumbnail)
    }
}
