import Foundation

/// One turn on one connection. Model time includes request latency and stops during tool execution.
final class TurnOutputRate {
    let id: String
    let witnessedStart: Bool
    private let harness: Harness
    private var stream = StreamOutputRate()
    private var requestStart: TimeInterval?
    private var requestEnd: TimeInterval?
    private var requestTokens: Int?
    private var closedSeconds = 0.0
    private var closedRequests = 0
    private var measuredTokens = 0.0
    private var measuredSeconds = 0.0
    private var incomplete = false
    // Receipts arrive in request order, sometimes after the next tool starts.
    private var pendingDurations: ArraySlice<TimeInterval> = []
    private var recentTokens = 0.0
    private var recentSeconds = 0.0
    private var turnTokens: Int?

    init(id: String, harness: Harness, witnessedStart: Bool) {
        self.id = id
        self.harness = harness
        self.witnessedStart = witnessedStart
    }

    var live: Int? {
        let rate = recentSeconds > 0 ? recentTokens / recentSeconds : stream.rate
        return rate.flatMap { Int(exactly: $0.rounded()) }
    }

    /// Weight by model time, keeping roughly the last ten seconds influential.
    /// Ignore requests too short to distinguish generation from pipe buffering.
    private func observe(tokens: Double, seconds: TimeInterval) {
        guard tokens > 0, seconds >= 0.5 else {
            incomplete = true
            return
        }
        measuredTokens += tokens
        measuredSeconds += seconds
        let retain = exp(-seconds / 10)
        recentTokens = retain * recentTokens + tokens
        recentSeconds = retain * recentSeconds + seconds
    }

    func record(_ method: String, _ params: JSONObject, at now: TimeInterval) {
        switch method {
        case "turn/modelActivity":
            guard let activity = params["activity"] as? JSONObject else { return }
            switch activity["type"] as? String {
            case "generating": begin(at: now)
            case "waitingForTool": end(at: now)
            case "toolInput":
                if let tokens = (activity["estimatedTokens"] as? NSNumber)?.doubleValue {
                    stream.record(tokens, at: requestEnd ?? now)
                }
            case "usage":
                guard let tokens = activity["outputTokens"] as? Int, tokens >= 0 else { return }
                if harness == .claude { report(tokens, at: now) }
                else { turnTokens = tokens }
            default: break
            }
        case "item/agentMessage/delta", "item/reasoning/textDelta", "item/plan/delta":
            if let text = params["delta"] as? String, let item = params["itemId"] as? String {
                stream.record(text, item: item, at: requestEnd ?? now)
            }
        default: break
        }
    }

    /// Codex's per-request report can arrive after a tool and even after the next request began.
    func codexReport(_ tokens: Int, at now: TimeInterval) {
        if let seconds = pendingDurations.popFirst() {
            observe(tokens: Double(tokens), seconds: seconds)
        } else { report(tokens, at: now) }
    }

    private func begin(at now: TimeInterval) {
        if let start = requestStart, let end = requestEnd {
            closedSeconds += max(0, end - start)
            closedRequests += 1
            if requestTokens == nil, harness == .codex {
                pendingDurations.append(max(0, end - start))
            } else if requestTokens == nil, harness == .claude { incomplete = true }
        }
        // A new start without an end supersedes a transport attempt.
        requestStart = now
        requestEnd = nil
        requestTokens = nil
        stream.resume(at: now)
    }

    private func end(at now: TimeInterval) {
        guard requestStart != nil else { return }
        if requestEnd == nil { requestEnd = now }
    }

    private func report(_ tokens: Int, at now: TimeInterval) {
        guard let start = requestStart, requestTokens == nil else { return }
        end(at: now)
        requestTokens = tokens
        observe(tokens: Double(tokens), seconds: (requestEnd ?? now) - start)
    }

    /// Times and counts must cover the same requests. Without a complete provider count, use
    /// matched streamed tokens and intervals for the estimate. Attaching mid-turn is live-only.
    func summary(at now: TimeInterval, durationMs: Int? = nil) -> OutputSpeed? {
        guard witnessedStart else { return nil }
        // Generating and per-request receipts cover the same work. The
        // terminal Codex total also includes background compaction, which
        // has no corresponding generation timer.
        if measuredSeconds > 0 {
            let mismatch = harness == .codex && turnTokens.map(Double.init) != measuredTokens
            let partial = incomplete || !pendingDurations.isEmpty || requestTokens == nil
            return OutputSpeed(value: measuredTokens / measuredSeconds, estimated: partial || mismatch)
        }

        // Antigravity only reports a turn total. Some Codex connections
        // may also have missed every individual receipt.
        if let tokens = turnTokens, tokens > 0 {
            if let start = requestStart {
                let seconds = closedSeconds + max(0, (requestEnd ?? now) - start)
                if seconds >= 0.5 * Double(closedRequests + 1) {
                    return OutputSpeed(value: Double(tokens) / seconds, estimated: harness == .codex)
                }
            }
            // A replay can deliver entire requests in a burst. The recorded
            // duration includes tool waits, but still spans all billed output.
            if let durationMs, durationMs >= 500 {
                return OutputSpeed(value: Double(tokens) * 1000 / Double(durationMs), estimated: true)
            }
        }
        return stream.average.map { OutputSpeed(value: $0, estimated: true) }
    }
}

struct OutputSpeed: Codable, Equatable {
    let value: Double
    let estimated: Bool

    var label: String { String(format: "%.0f tok/s", value.rounded()) }
}
