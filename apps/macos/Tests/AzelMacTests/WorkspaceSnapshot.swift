import AppKit
import XCTest

private struct SurfaceRun {
    let span: Range<Int>
    let tone: Int
}

private struct Measurement {
    let label: String
    let values: [Int]
    let tolerance: Int
    var description: String { label + ": " + values.map(String.init).joined(separator: ", ") }

    func matches(_ line: Substring) -> Bool {
        let fields = line.split(separator: ":", maxSplits: 1)
        guard fields.count == 2, fields[0] == label else { return false }
        let numbers = fields[1].split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        return numbers.count == values.count && zip(numbers, values).allSatisfy { reference, value in
            guard let reference else { return false }
            return abs(reference - value) <= tolerance
        }
    }
}

/// Measure workspace surfaces and transcript text in point coordinates. Sample the actual colors
/// because AppKit's grayscale conversion and bundled controls vary across macOS versions.
func assertDarkWorkspaceSnapshot(_ image: NSBitmapImageRep, size: NSSize, composerFont: NSFont,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
    let width = Int(size.width), height = Int(size.height)
    func gray(_ x: Int, _ y: Int) -> Int {
        let px = x * image.pixelsWide / width
        let py = y * image.pixelsHigh / height
        let color = image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)
        return Int(((color?.redComponent ?? 1) * 255).rounded())
    }

    let row = height / 2
    let canvas = gray(width - 32, row)
    let sidebar = gray(100, row)
    let dividers = (0..<320).filter { gray($0, row) > max(canvas, sidebar) + 3 }
    let column = width * 2 / 3
    var runs: [SurfaceRun] = []
    var start = row
    var tone = gray(column, start)
    for y in (row + 1)...height {
        let next = y < height ? gray(column, y) : -255
        if abs(next - tone) > 1 {
            if y - start >= 12 && tone > canvas + 1 { runs.append(.init(span: start..<y, tone: tone)) }
            start = y
            tone = next
        }
    }

    // An existing chat uses the compact composer, with no new-chat context strip.
    let composer = runs.max { $0.span.count < $1.span.count }
    let contextAbove = runs.last { $0.span.upperBound <= (composer?.span.lowerBound ?? 0) }
    XCTAssertNil(contextAbove, "An existing chat should not show the new-chat context strip.", file: file, line: line)
    func bounds(_ run: SurfaceRun?) -> [Int] {
        guard let run else { return [-1, -1, -1, -1] }
        let y = run.span.lowerBound + run.span.count / 2
        let pixels = (300..<width).filter { abs(gray($0, y) - run.tone) <= 1 }
        return [pixels.first ?? -1, run.span.lowerBound, pixels.last.map { $0 + 1 } ?? -1, run.span.upperBound]
    }

    let palette = [canvas, sidebar, composer?.tone ?? -1]
    // The brightest pixels inside each text region are the fully covered parts of the glyphs.
    func brightestText(_ xs: Range<Int>, _ ys: Range<Int>) -> Int {
        var brightest = 0
        for y in ys {
            for x in xs { brightest = max(brightest, gray(x, y)) }
        }
        return brightest
    }
    let transcript = [brightestText(880..<1095, 60..<98), brightestText(365..<725, 125..<156),
                      brightestText(375..<475, 193..<222), brightestText(365..<465, 231..<273)]
    let userBottom = (60..<98).last { brightestText(880..<1095, $0..<($0 + 1)) > canvas + 90 }
    let replyTop = (105..<166).first { brightestText(365..<725, $0..<($0 + 1)) > canvas + 90 }
    let measurements = [
        Measurement(label: "Window width, height (pt)", values: [width, height], tolerance: 0),
        Measurement(label: "Rail, sidebar trailing edges (pt)", values: [dividers.first ?? -1, dividers.last ?? -1], tolerance: 3),
        Measurement(label: "Composer left, top, right, bottom (pt)", values: bounds(composer), tolerance: 12),
        Measurement(label: "Canvas, sidebar, composer grayscale (0–255)",
                    values: palette, tolerance: 12),
        Measurement(label: "Gap below user text including hover actions (pt)",
                    values: [(replyTop ?? 0) - (userBottom ?? 0)], tolerance: 4),
        Measurement(label: "User message, reply, code, heading grayscale (0–255)",
                    values: transcript, tolerance: 8),
    ]
    let ordered = sidebar <= canvas && canvas < (composer?.tone ?? 0)
    let typeface = "Composer font: \(composerFont.familyName ?? "unknown"), \(Int(composerFont.pointSize)) pt"
    let projection = ([typeface] + measurements.map(\.description)).joined(separator: "\n") + "\n"
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Snapshots")
    let baseline = directory.appendingPathComponent("desktop_ui__workspace_dark.snap")
    let stored = try? String(contentsOf: baseline, encoding: .utf8)
    let expected = stored.flatMap { text in text.range(of: "\n---\n").map { String(text[$0.upperBound...]) } } ?? ""
    let rows = expected.split(separator: "\n")
    if ordered && rows.first == Substring(typeface) && rows.count == measurements.count + 1
        && zip(measurements, rows.dropFirst()).allSatisfy({ $0.matches($1) }) { return }

    let snapshot = """
    ---
    source: "../apps/macos/Tests/AzelMacTests/DesktopUITests.swift"
    expression: dark workspace typeface, surface bounds and palette
    ---
    \(projection)
    """
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let pending = baseline.appendingPathExtension("new")
    try snapshot.write(to: pending, atomically: true, encoding: .utf8)
    XCTFail("""
    Workspace appearance changed. Expected:
    \(expected)
    Actual:
    \(projection)
    Coordinate tolerance: 3 pt for the sidebar and 12 pt for the composer.
    Grayscale tolerance: 12 levels. The composer must be visible against the workspace.
    Review \(pending.path) before accepting it.
    """, file: file, line: line)
}
