import AppKit

/// Decode local artwork serially off the main thread. Retaining the full
/// image for each 14-point icon made a single menu surprisingly expensive.
actor PluginIcons {
    static let shared = PluginIcons()

    private final class Entry {
        let version: PreviewFileVersion
        let image: CGImage

        init(version: PreviewFileVersion, image: CGImage) {
            self.version = version
            self.image = image
        }
    }

    private let icons = NSCache<NSString, Entry>()

    init() {
        icons.countLimit = 100
        icons.totalCostLimit = 2 * 1024 * 1024
    }

    func thumbnail(_ path: String) -> CGImage? {
        guard !path.isEmpty, !Task.isCancelled else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let version = PreviewFileVersion(url)
        let key = path as NSString
        if let hit = icons.object(forKey: key), hit.version == version { return hit.image }
        let image = autoreleasepool {
            AssetImage.Request(bytes: nil, url: url, pixels: 42, fill: false).decode()?.bitmap ?? nativeThumbnail(url)
        }
        if let image {
            let cost = image.bytesPerRow * image.height
            icons.setObject(Entry(version: version, image: image), forKey: key, cost: cost)
        }
        return image
    }

    /// Keep formats handled by AppKit but missing from Image I/O, such as PDF.
    private func nativeThumbnail(_ url: URL) -> CGImage? {
        guard !Task.isCancelled, let image = NSImage(contentsOf: url) else { return nil }
        let size = image.size
        let side = max(size.width, size.height)
        guard side.isFinite, min(size.width, size.height) > 0 else { return nil }
        let width = max(1, Int((size.width / side * 42).rounded()))
        let height = max(1, Int((size.height / side * 42).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        return rep.cgImage
    }
}
