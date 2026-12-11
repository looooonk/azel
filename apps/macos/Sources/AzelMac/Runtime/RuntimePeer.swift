import Darwin
import Foundation

/// One bidirectional, line-delimited app-server connection. The serial pipe reader
/// keeps requests, notifications and replies ordered before the UI observes them.
@MainActor
final class RuntimePeer {
    let harness: Harness
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writer = DispatchQueue(label: "azel.desktop.runtime.write")
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<JSONObject, Error>] = [:]
    private var timeouts: [Int: Task<Void, Never>] = [:]
    private var closed = false
    var onMessage: ((JSONObject, TimeInterval) -> Void)?
    var onExit: ((String) -> Void)?

    init(harness: Harness, executable: URL, arguments: [String], environment: [String: String]? = nil) {
        self.harness = harness
        process.executableURL = executable
        process.arguments = arguments
        // Assigning nil explicitly gives a Foundation child an empty environment.
        if let environment { process.environment = environment }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    static func bundled(_ harness: Harness) -> RuntimePeer {
        var helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
        #if DEBUG
        // Xcode and swift run launch the SwiftPM executable outside a bundle.
        // Production apps always use their own signed helpers.
        if Bundle.main.bundleURL.pathExtension != "app",
           let path = ProcessInfo.processInfo.environment["AZEL_DESKTOP_HELPERS"], path.hasPrefix("/") {
            helpers = URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        let name = harness == .codex ? "codex" : "azel-desktop-server"
        var environment: [String: String]?
        if harness == .codex {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = helpers.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
            environment = env
        }
        // One desktop server per bridged harness. The Antigravity one finds `agy` where Google's installer puts it
        // when a Finder launch leaves it off PATH.
        let arguments: [String] = switch harness {
        case .codex: ["-c", "analytics.enabled=false", "app-server", "--stdio"]
        case .claude: []
        case .antigravity: ["antigravity"]
        }
        return RuntimePeer(harness: harness, executable: helpers.appendingPathComponent(name),
                           arguments: arguments, environment: environment)
    }

    func launch() throws {
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let reader = output.fileHandleForReading
        let packets = AsyncStream<(JSONObject, TimeInterval)> { stream in
            DispatchQueue.global(qos: .userInitiated).async {
                // Read once per available chunk. Foundation may try to fill
                // the entire requested size before returning a pipe read.
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                var tail = Data()
                var oversized = false
                while true {
                    let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    let receivedAt = ProcessInfo.processInfo.systemUptime
                    var start = 0
                    for index in 0..<count where buffer[index] == 10 {
                        if !oversized {
                            tail.append(contentsOf: buffer[start..<index])
                            if let message = (try? JSONSerialization.jsonObject(with: tail)) as? JSONObject {
                                stream.yield((message, receivedAt))
                            }
                        }
                        start = index + 1
                        tail.removeAll(keepingCapacity: false)
                        oversized = false
                    }
                    if !oversized {
                        tail.append(contentsOf: buffer[start..<count])
                        if tail.count > 64 * 1024 * 1024 {
                            tail.removeAll()
                            oversized = true
                        }
                    }
                }
                stream.finish()
            }
        }
        Task { [weak self] in
            for await (message, receivedAt) in packets {
                guard let self, !self.closed else { return }
                self.receive(message, at: receivedAt)
            }
            self?.finish("The runtime disconnected. Refresh to reconnect.")
        }
    }

    func request(_ method: String, _ params: JSONObject = [:]) async throws -> JSONObject {
        guard !closed else { throw DesktopError("The runtime is offline.") }
        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            // A turn can be accepted while its acknowledgment is delayed.
            // Keep ownership-changing requests pending until the reply or disconnect.
            // The first Statistics read indexes local history of unbounded size.
            if !["thread/start", "thread/resume", "turn/start", "statistics/read"].contains(method) {
                timeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 90_000_000_000) } catch { return }
                    self?.timeouts[id] = nil
                    self?.pending.removeValue(forKey: id)?.resume(throwing: DesktopError("\(method) timed out."))
                }
            }
            do { try write(["id": id, "method": method, "params": params]) }
            catch {
                timeouts.removeValue(forKey: id)?.cancel()
                pending.removeValue(forKey: id)?.resume(throwing: error)
            }
        }
    }

    func write(_ object: JSONObject) throws {
        guard !closed else { throw DesktopError("The runtime is offline.") }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(10)
        let packet = data
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            do { try handle.write(contentsOf: packet) }
            catch { Task { @MainActor in self?.finish("Could not write to the runtime.") } }
        }
    }

    private func receive(_ message: JSONObject, at receivedAt: TimeInterval) {
        if message["method"] != nil { onMessage?(message, receivedAt); return }
        guard let id = message["id"] as? Int, let waiter = pending.removeValue(forKey: id) else { return }
        timeouts.removeValue(forKey: id)?.cancel()
        if let error = message["error"] as? JSONObject {
            waiter.resume(throwing: DesktopError(error["message"] as? String ?? "The request failed."))
        } else {
            waiter.resume(returning: message["result"] as? JSONObject ?? [:])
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
        for timer in timeouts.values { timer.cancel() }
        timeouts.removeAll()
        for waiter in pending.values { waiter.resume(throwing: DesktopError(reason)) }
        pending.removeAll()
        onExit?(reason)
    }
}
