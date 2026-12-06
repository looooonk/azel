import AppKit

/// Inspect the actual colored lines. System text recognition varies with font rasterization
/// and can misread the text of a correct diff, especially on a single-resolution display.
enum RenderedDiffLayout {
    case unified, split

    func appears(in image: NSBitmapImageRep) -> Bool {
        let columns = 48
        var sawDeletedRow = false
        for y in stride(from: 0, to: image.pixelsHigh, by: max(1, image.pixelsHigh / 160)) {
            var deleted = 0, added = 0
            var addedOnRight = 0, deletedOnLeft = 0
            for column in 0..<columns {
                let x = (2 * column + 1) * image.pixelsWide / (2 * columns)
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                if r - max(g, b) > 0.025 {
                    deleted += 1
                    if column < columns / 2 { deletedOnLeft += 1 }
                }
                if g - max(r, b) > 0.025 {
                    added += 1
                    if column >= columns / 2 { addedOnRight += 1 }
                }
            }
            switch self {
            case .split:
                if deletedOnLeft >= columns / 6 && addedOnRight >= columns / 6 { return true }
            case .unified:
                if deleted > columns / 2 { sawDeletedRow = true }
                if sawDeletedRow && added > columns / 2 { return true }
            }
        }
        return false
    }
}
