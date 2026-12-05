import AppKit
import XCTest

/// Project the rendered window into surface bounds. Broad luminance bands and 10-point
/// rounding keep font rasterization, display scaling, and native corner pixels out of the diff.
func assertDarkWorkspaceSnapshot(_ image: NSBitmapImageRep, size: NSSize,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
    let width = Int(size.width), height = Int(size.height)
    func gray(_ x: Int, _ y: Int) -> Int {
        let px = x * image.pixelsWide / width
        let py = y * image.pixelsHigh / height
        let color = image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)
        return Int(((color?.redComponent ?? 1) * 255).rounded())
    }
    func rounded(_ value: Int) -> Int { Int((Double(value) / 10).rounded()) * 10 }
    func span(_ points: [Int]) -> String {
        guard let first = points.first, let last = points.last else { return "missing" }
        return "\(rounded(first))..\(rounded(last + 1))"
    }
    func panel(_ tones: Range<Int>, at row: Int) -> String {
        // Both scans cross the flat middle of the panel, away from its rounded corners.
        let xs = (300..<width).filter { tones.contains(gray($0, row)) }
        let ys = (height / 2..<height).filter { tones.contains(gray(800, $0)) }
        return "x \(span(xs)), y \(span(ys))"
    }
    let dividers = (0..<320).filter { gray($0, height / 2) > 20 }.map(rounded)
    let sidebar = (0..<width).filter { (5..<13).contains(gray($0, height / 2)) }
    let canvas = (0..<width).filter { gray($0, height / 2) < 5 }
    let projection = """
    Window \(width) × \(height) pt
    Bounds rounded to 10 pt, measured from the top left
    Sidebar              x \(span(sidebar))
    Navigation dividers  x \(Set(dividers).sorted().map(String.init).joined(separator: ", "))
    Canvas               x \(span(canvas))
    Context strip        \(panel(13..<23, at: height - 125))
    Composer             \(panel(23..<41, at: height - 65))

    """
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Snapshots")
    let baseline = directory.appendingPathComponent("desktop_ui__workspace_dark.snap")
    let stored = try? String(contentsOf: baseline, encoding: .utf8)
    if let stored, let end = stored.range(of: "\n---\n"), stored[end.upperBound...] == projection { return }
    let snapshot = """
    ---
    source: "../apps/macos/Tests/AzelMacTests/DesktopUITests.swift"
    expression: dark workspace surface bounds
    ---
    \(projection)
    """

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let pending = baseline.appendingPathExtension("new")
    try snapshot.write(to: pending, atomically: true, encoding: .utf8)
    XCTFail("Workspace appearance changed. Compare \(pending.path) with its .snap baseline before accepting it.", file: file, line: line)
}
