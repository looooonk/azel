import Foundation

/// Fallback for providers without usage receipts. A buffered tool call can
/// arrive in several reads just microseconds apart. Time the whole request,
/// never the gaps between those reads.
struct StreamOutputRate {
    private var start: TimeInterval?
    private var anchored = false
    private var firstPacket: TimeInterval?
    private var lastPacket: TimeInterval?
    private var tokens = 0.0
    private var measuredTokens = 0.0
    private var measuredSeconds = 0.0
    private var itemID: String?
    private var previous: Unicode.Scalar = "\0"

    private var seconds: TimeInterval {
        guard let start, let lastPacket, lastPacket - start >= 0.5 else { return 0 }
        return lastPacket - start
    }

    var rate: Double? {
        // Keep the previous reading while the first buffered batch arrives.
        if seconds > 0, firstPacket != lastPacket { return tokens / seconds }
        return measuredSeconds > 0 ? measuredTokens / measuredSeconds : nil
    }

    var average: Double? {
        let duration = measuredSeconds + seconds
        guard duration > 0 else { return nil }
        return (measuredTokens + (seconds > 0 ? tokens : 0)) / duration
    }

    mutating func resume(at now: TimeInterval? = nil) {
        if seconds > 0 {
            measuredTokens += tokens
            measuredSeconds += seconds
        }
        start = now
        anchored = now != nil
        firstPacket = nil
        lastPacket = nil
        tokens = 0
        itemID = nil
    }

    mutating func record(_ text: String, item: String, at now: TimeInterval) {
        if item != itemID { previous = "\0"; itemID = item }
        var tokens = 0.0
        for scalar in text.unicodeScalars {
            tokens += Self.weight(scalar, after: previous)
            previous = scalar
        }
        record(tokens, at: now)
    }

    mutating func record(_ count: Double, at now: TimeInterval) {
        guard count > 0, count.isFinite, now >= (lastPacket ?? start ?? now) else { return }
        // On a mid-request attachment the first batch has no known start.
        if !anchored, let lastPacket, now - lastPacket > 3 { resume() }
        if firstPacket == nil { firstPacket = now }
        lastPacket = now
        if start == nil { start = now }
        if anchored || now != start { tokens += count }
    }

    /// The TUI's incremental o200k-calibrated weights (protocol/src/output_tokens.rs).
    private static func weight(_ c: Unicode.Scalar, after p: Unicode.Scalar) -> Double {
        let n = c.value, prior = p.value
        let base: Double
        switch n {
        case 65...90, 97...122: base = 0.05
        case 48...57: return (48...57).contains(prior) ? 0.34 : 1.1
        case 10: return 0.85
        case _ where c.properties.isWhitespace: return p.properties.isWhitespace ? 0.04 : 0
        case 0..<128: return 0.54
        case 128...0x24f: base = 0.5
        case 0x250...0x7ff: base = 0.18
        case 0x900...0xdff: return 0.45
        case 0x800...0xffff: return 0.72
        default: return 1.75
        }
        let wordStart = !p.properties.isAlphabetic || ((97...122).contains(prior) && (65...90).contains(n))
        return base + (c.properties.isAlphabetic && wordStart ? 0.85 : 0)
    }
}
