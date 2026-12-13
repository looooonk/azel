import Foundation

/// One turn on one connection. Model time includes request latency and stops during tool execution.
/// The stream estimate uses only intervals between arriving model packets.
final class TurnOutputRate {
    let id: String
    let witnessedStart: Bool
    private let harness: Harness
    private var stream = StreamOutputRate()
    private var requestStart: TimeInterval?
    private var requestEnd: TimeInterval?
    private var requestTokens: Int?
    private var closedSeconds = 0.0
    private var closedTokens = 0.0
    private var pendingCodexReports = 0
    private var missingClaudeReport = false
    private var turnTokens: Int?

    init(id: String, harness: Harness, witnessedStart: Bool) {
        self.id = id
        self.harness = harness
        self.witnessedStart = witnessedStart
    }

    var live: Int? { stream.rate.flatMap { Int(exactly: $0.rounded()) } }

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
        if pendingCodexReports > 0 {
            pendingCodexReports -= 1
            closedTokens += Double(tokens)
        } else { report(tokens, at: now) }
    }

    private func begin(at now: TimeInterval) {
        if let start = requestStart, let end = requestEnd {
            closedSeconds += max(0, end - start)
            if let tokens = requestTokens { closedTokens += Double(tokens) }
            else if harness == .codex { pendingCodexReports += 1 }
            else if harness == .claude { missingClaudeReport = true }
        }
        // A new start without an end supersedes a transport attempt.
        requestStart = now
        requestEnd = nil
        requestTokens = nil
        stream.resume()
    }

    private func end(at now: TimeInterval) {
        guard requestStart != nil else { return }
        if requestEnd == nil { requestEnd = now }
    }

    private func report(_ tokens: Int, at now: TimeInterval) {
        guard let start = requestStart else { return }
        end(at: now)
        requestTokens = tokens
        stream.seed(tokens: tokens, seconds: (requestEnd ?? now) - start)
    }

    /// Times and counts must cover the same requests. Without a complete provider count, use
    /// matched streamed tokens and intervals, marked approximate. Attaching mid-turn is live-only.
    func summary(at now: TimeInterval) -> OutputSpeed? {
        guard witnessedStart else { return nil }
        let measuredTokens = closedTokens + Double(requestTokens ?? 0)
        let reported: Double?
        switch harness {
        case .claude:
            reported = !missingClaudeReport && requestTokens != nil ? measuredTokens : nil
        case .codex:
            // A replayed or incomplete set of reports can disagree with the final turn receipt.
            reported = turnTokens.map(Double.init).flatMap { total in
                if pendingCodexReports == 0, requestTokens != nil, measuredTokens != total { return nil }
                return total
            }
        case .antigravity:
            reported = turnTokens.map(Double.init)
        }
        if let tokens = reported, tokens > 0, let start = requestStart {
            var seconds = closedSeconds
            // A cancelled, unbilled Codex retry contributes neither tokens nor time.
            let unbilled = harness == .codex && requestTokens == nil && tokens == closedTokens && pendingCodexReports == 0
            if !unbilled { seconds += max(0, (requestEnd ?? now) - start) }
            if seconds >= 0.1 { return OutputSpeed(value: tokens / seconds, estimated: false) }
        }
        return stream.average.map { OutputSpeed(value: $0, estimated: true) }
    }
}

struct OutputSpeed: Codable, Equatable {
    let value: Double
    let estimated: Bool

    var label: String { (estimated ? "≈" : "") + String(format: "%.0f tok/s", value.rounded()) }
}
