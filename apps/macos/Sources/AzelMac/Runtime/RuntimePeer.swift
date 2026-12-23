import Darwin
import Foundation

/// One bidirectional, line-delimited app-server connection. The serial pipe reader
/// keeps requests, notifications and replies ordered before the UI observes them.
@MainActor
final class RuntimePeer {
    let harness: Harness
    private let process = Process()
    private let packetLimit: Int
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "azel.desktop.runtime.write", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var nextID = 0
    typealias ApplySnapshot = @MainActor (JSONObject) async -> Void

    private struct Pending {
        let continuation: CheckedContinuation<JSONObject, Error>
        let applySnapshot: ApplySnapshot?
        var timeout: Task<Void, Never>?
    }

    private var pending: [Int: Pending] = [:]
    private(set) var closed = false
    var onMessage: (@MainActor (JSONObject, TimeInterval) async -> Void)?
    var onExit: ((String) -> Void)?

    init(harness: Harness, executable: URL, arguments: [String], environment: [String: String]? = nil,
         packetLimit: Int = RuntimePacketLimit.bytes) {
        self.packetLimit = packetLimit
        self.harness = harness
        process.executableURL = executable
        process.arguments = arguments
        // Assigning nil explicitly gives a Foundation child an empty environment.
        if let environment { process.environment = environment }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    static var helpers: URL {
        var helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
        #if DEBUG
        // Xcode and swift run launch the SwiftPM executable outside a bundle.
        // Production apps always use their own signed helpers.
        if Bundle.main.bundleURL.pathExtension != "app",
           let path = ProcessInfo.processInfo.environment["AZEL_DESKTOP_HELPERS"], path.hasPrefix("/") {
            helpers = URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return helpers
    }

    static func bundled(_ harness: Harness, agentEndpoint: String? = nil) -> RuntimePeer {
        let helpers = Self.helpers
        let name = harness == .codex ? "codex" : "azel-desktop-server"
        var environment: [String: String]?
        if harness == .codex {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = helpers.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            environment = env
        }
        // One desktop server per bridged harness. The Antigravity one finds `agy` where Google's installer puts it
        // when a Finder launch leaves it off PATH.
        var arguments: [String] = switch harness {
        // A managed turn may move this conversation to a private tool
        // connection as soon as its last subscriber releases it.
        case .codex: ["-c", "analytics.enabled=false", "-c", "thread_unload_delay_secs=0", "app-server", "--stdio"]
        case .claude: []
        case .antigravity: ["antigravity"]
        }
        if let endpoint = agentEndpoint {
            if harness == .codex {
                var flags = ["-c", "features.multi_agent=false", "-c", "features.multi_agent_v2={enabled=true,disable_native_tools=true}"]
                if !endpoint.isEmpty {
                    // JSON string escaping is also valid for TOML basic strings.
                    let command = helpers.appendingPathComponent("azel-desktop-server").path
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .withoutEscapingSlashes
                    let encoded = try? encoder.encode(command)
                    let literal = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    flags += ["-c", "mcp_servers.azel_agents={command=\(literal),args=[\"agent-mcp\",\"\(endpoint)\"],required=true,default_tools_approval_mode=\"approve\"}"]
                }
                arguments.insert(contentsOf: flags, at: 0)
            } else {
                arguments = [harness.rawValue, endpoint]
            }
        }
        return RuntimePeer(harness: harness, executable: helpers.appendingPathComponent(name),
                           arguments: arguments, environment: environment)
    }

    func launch() throws {
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let packets = RuntimePackets(reader: output.fileHandleForReading, limit: packetLimit)
        Task { [weak self] in
            defer { packets.cancel() }
            for await batch in packets.batches {
                guard let self else { return }
                for message in batch.messages {
                    guard !self.closed else { return }
                    if message["method"] != nil { await self.onMessage?(message, batch.receivedAt) }
                    else { await self.receiveReply(message) }
                }
            }
            self?.finish("The runtime disconnected. Refresh to reconnect.")
        }
    }

    /// A subscription snapshot must be installed before delivering the next
    /// notification on this pipe. Its callback may parse off the main actor
    /// but must not wait for another request on the same connection.
    func request(_ method: String, _ params: JSONObject = [:], input: ComposerInput? = nil,
                 backgroundTimeout: UInt64? = nil, applySnapshot: ApplySnapshot? = nil) async throws -> JSONObject {
        guard !closed else { throw DesktopError("The runtime is offline.") }
        nextID += 1
        let id = nextID
        // A new query supersedes this read. Release the waiter immediately
        // and ignore any late reply without cancelling the shared connection.
        if method == "thread/list", params["searchTerm"] != nil {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await sendRequest(id: id, method: method, params: params, input: input, applySnapshot: applySnapshot)
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.fail(id, with: CancellationError())
                }
            }
        }
        return try await sendRequest(id: id, method: method, params: params, input: input, timeout: backgroundTimeout, applySnapshot: applySnapshot)
    }

    private func sendRequest(id: Int, method: String, params: JSONObject, input: ComposerInput?,
                             timeout: UInt64? = nil, applySnapshot: ApplySnapshot?) async throws -> JSONObject {
        try await withCheckedThrowingContinuation { continuation in
            var request = Pending(continuation: continuation, applySnapshot: applySnapshot)
            // A turn can be accepted while its acknowledgment is delayed.
            // Keep ownership-changing requests pending until the reply or disconnect.
            // The first reads for Statistics and Usage index local history of unbounded size.
            if timeout != nil || !["thread/start", "thread/resume", "thread/fork", "thread/revert", "turn/start", "statistics/read", "statistics/limits"].contains(method) {
                request.timeout = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: (timeout ?? 90) * 1_000_000_000) } catch { return }
                    self?.fail(id, with: DesktopError("\(method) timed out."))
                }
            }
            pending[id] = request
            // Encode on the same serial queue that writes the bytes. A
            // large image must not block the UI or let a later edit overtake it.
            enqueue(request: id) {
                var fields = params
                if let input { fields["input"] = try input.wireInput() }
                return try Self.packet(["id": id, "method": method, "params": fields])
            }
        }
    }

    nonisolated private static func packet(_ object: JSONObject) throws -> Data {
        // Foundation raises an Objective-C exception for some invalid
        // values (including nonfinite numbers), bypassing Swift's catch.
        guard JSONSerialization.isValidJSONObject(object) else {
            throw DesktopError("The request cannot be encoded as JSON.")
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        data.append(10)
        return data
    }

    func write(_ object: JSONObject) throws {
        guard !closed else { throw DesktopError("The runtime is offline.") }
        let data = try Self.packet(object)
        enqueue { data }
    }

    private func enqueue(request id: Int? = nil, encode: @escaping () throws -> Data) {
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            let packet: Data
            do { packet = try encode() }
            catch {
                Task { @MainActor in
                    guard let self, let id else { return }
                    self.fail(id, with: error)
                }
                return
            }
            do { try handle.write(contentsOf: packet) }
            catch { Task { @MainActor in self?.finish("Could not write to the runtime.") } }
        }
    }

    private func fail(_ id: Int, with error: Error) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout?.cancel()
        request.continuation.resume(throwing: error)
    }

    private func receiveReply(_ message: JSONObject) async {
        guard let id = message["id"] as? Int, let request = pending.removeValue(forKey: id) else { return }
        request.timeout?.cancel()
        if let limit = message["error"] as? RuntimePacketLimit {
            request.continuation.resume(throwing: limit)
        } else if let error = message["error"] as? JSONObject {
            request.continuation.resume(throwing: DesktopError(error["message"] as? String ?? "The request failed."))
        } else {
            let result = message["result"] as? JSONObject ?? [:]
            if let apply = request.applySnapshot { await apply(result) }
            request.continuation.resume(returning: result)
        }
    }

    func shutdown() {
        onExit = nil
        finish("The app closed the connection.", graceful: true)
    }

    private func finish(_ reason: String, graceful: Bool = false) {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        if graceful {
            // The helpers own their children and clean them up on stdin EOF.
            let child = process
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if child.isRunning { child.terminate() }
            }
        } else if process.isRunning { process.terminate() }
        for request in pending.values {
            request.timeout?.cancel()
            request.continuation.resume(throwing: DesktopError(reason))
        }
        pending.removeAll()
        onExit?(reason)
    }
}
