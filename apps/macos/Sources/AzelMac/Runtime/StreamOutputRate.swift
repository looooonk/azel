import Foundation

/// Measures packets within continuous stretches of model output. Request boundaries and quiet
/// gaps start a fresh sample, but the last measured speed stays visible until a new one is ready.
struct StreamOutputRate {
    private(set) var rate: Double?
    private var lastPacket: TimeInterval?
    private var firstPacket: TimeInterval?
    private var pendingTokens = 0.0
    private var pendingSeconds = 0.0
    private var lastSampleGain = 0.0
    private var measuredTokens = 0.0
    private var measuredSeconds = 0.0
    private var itemID: String?
    private var previous: Unicode.Scalar = "\0"

    var average: Double? {
        measuredSeconds >= 0.1 ? measuredTokens / measuredSeconds : nil
    }

    mutating func resume() {
        firstPacket = nil
        lastPacket = nil
        itemID = nil
        // Keep short, timed intervals from either side of a tool call in the same sample.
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

    mutating func record(_ tokens: Double, at now: TimeInterval) {
        guard tokens > 0, tokens.isFinite else { return }
        defer { lastPacket = now }
        guard let lastPacket, now - lastPacket <= 3 else { firstPacket = now; return }
        // A pipe read may carry several notifications from one buffered first packet.
        guard now != firstPacket, now >= lastPacket else { return }
        let seconds = now - lastPacket
        measuredTokens += tokens
        measuredSeconds += seconds
        // All notifications from one pipe read share a timestamp. If its first fragment
        // closed a sample, add the remaining fragments to that same smoothed sample.
        if seconds == 0, pendingSeconds == 0, let rate {
            self.rate = rate + lastSampleGain * tokens
            return
        }
        pendingTokens += tokens
        pendingSeconds += seconds
        guard pendingSeconds >= 0.1 else { return }
        let sample = pendingTokens / pendingSeconds
        let weight = -expm1(-pendingSeconds / 1.5)
        lastSampleGain = (rate == nil ? 1 : weight) / pendingSeconds
        rate = rate.map { $0 + weight * (sample - $0) } ?? sample
        pendingSeconds = 0
        pendingTokens = 0
    }

    /// Hidden or fully buffered output may have a provider count but no timed stream packets.
    mutating func seed(tokens: Int, seconds: TimeInterval) {
        if rate == nil, tokens > 0, seconds >= 0.1 { rate = Double(tokens) / seconds }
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
