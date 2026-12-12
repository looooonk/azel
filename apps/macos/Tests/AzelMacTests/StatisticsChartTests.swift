import Charts
import SwiftUI
import XCTest
@testable import AzelMac

extension StatisticsTests {
    func testChartRoundsStackedTotalsAndPromotesAtUnitBoundaries() {
        func label(_ first: Int64, _ second: Int64 = 0) -> String {
            TokenSummary.Bucket(day: Date(), tokens: [.codex: first, .claude: second]).tokenLabel
        }
        XCTAssertEqual(label(123_410_000, 50_000), "123.5M")
        XCTAssertEqual(label(850_000_000, 400_000_000), "1.3B")
        XCTAssertEqual(label(999_949_999), "999.9M")
        XCTAssertEqual(label(999_950_000), "1.0B")
        XCTAssertEqual(label(999_950), "1.0M")
        XCTAssertEqual(label(45_600), "45.6 thousand tokens")
        XCTAssertEqual(label(17), "17 tokens")
    }
}

@Observable private final class TestChartPointer {
    var point = CGPoint.zero
}

extension FilePreviewTests {
    func testTooltipStaysCenteredAboveTheHoveredStack() async throws {
        let end = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2024, month: 3, day: 11)))
        for days in [1, 240] {
            let start = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -days, to: end))
            let records = [
                DailyTokens(day: start, harness: .claude, model: "Test", tokens: 834_567_890),
                DailyTokens(day: start, harness: .codex, model: "Test", tokens: 400_000_000),
                DailyTokens(day: end, harness: .codex, model: "Test", tokens: 123_456_789)
            ]
            let report = TokenSummary(records, period: .all, anchor: end, now: end)
            let size = CGSize(width: 560, height: 300)
            let chartHeight: CGFloat = 132
            let pointer = TestChartPointer()
            let chart = Chart(report.buckets) { bucket in
                ForEach(Harness.allCases) { harness in
                    BarMark(x: .value("Date", bucket.day, unit: report.bucketUnit),
                            y: .value("Tokens", bucket.tokens[harness] ?? 0))
                        .foregroundStyle(.green)
                }
            }
            .chartOverlay { proxy in StatisticsBarTooltip(proxy: proxy, summary: report, pointer: pointer.point) }
            .frame(width: size.width - 48, height: chartHeight)
            .frame(width: size.width, height: size.height).hintHost()
            let window = window(chart, size: size)
            defer { window.orderOut(nil) }
            try await settle(window)

            // Measure the two painted stacks independently of the chart's date and token scales.
            let image = try bitmap(in: window)
            let scale = CGFloat(image.pixelsWide) / size.width
            var bars = [CGRect.null, CGRect.null]
            for y in stride(from: 0, to: image.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: image.pixelsWide, by: 3) {
                    guard let rgb = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          rgb.greenComponent - max(rgb.redComponent, rgb.blueComponent) > 0.25 else { continue }
                    let pixel = CGRect(x: CGFloat(x) / scale, y: size.height - CGFloat(y) / scale, width: 1, height: 1)
                    let index = pixel.midX < size.width / 2 ? 0 : 1
                    bars[index] = bars[index].union(pixel)
                }
            }
            for (index, bar) in bars.enumerated() {
                XCTAssertFalse(bar.isNull)
                guard !bar.isNull else { return }
                let amount = index == 0 ? "1.2B" : "123.5M"
                for fraction in [0.25, 0.75] {
                    let point = CGPoint(x: bar.minX + bar.width * fraction, y: bar.minY + bar.height * fraction)
                    pointer.point = CGPoint(x: point.x - 24, y: (size.height + chartHeight) / 2 - point.y)
                    _ = try await renderedCenter(amount, in: window, snapshot: "statistics-bar-\(days)-\(index)")
                    let bubble = try XCTUnwrap(visibleText(in: window).first { $0.0.contains(amount) }?.1)
                    XCTAssertEqual(bubble.x, bar.midX, accuracy: 4)
                    XCTAssertEqual(bubble.y - bar.maxY, 18, accuracy: 5)
                }
            }
            pointer.point = CGPoint(x: -1, y: -1)
            try await settle(window, 0.4)
            let labels = try visibleText(in: window).map(\.0)
            XCTAssertFalse(labels.contains { $0.contains("1.2B") || $0.contains("123.5M") })
        }
    }
}
