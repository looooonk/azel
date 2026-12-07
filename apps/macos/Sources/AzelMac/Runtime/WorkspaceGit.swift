import Foundation

/// Bounded, read-only Git process helpers shared by the Changes tab and file previews.
extension WorkspaceChanges {
    /// Standard output of a Git process, cut off at the caller's byte limit.
    struct GitOutput {
        var data: Data
        var status: Int32
        var truncated: Bool
    }

    private static let workers: OperationQueue = {
        let queue = OperationQueue()
        // Git processes block their thread; a small pool keeps a long list from spawning dozens at once.
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
        return queue
    }()

    /// Runs blocking Git work off the cooperative pool. Work that has not started when the caller
    /// is cancelled is skipped.
    static func background<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let state = CancellationState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                workers.addOperation {
                    if state.cancelled { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(with: Result(catching: work)) }
                }
            }
        } onCancel: { state.cancel() }
    }

    private final class CancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var cancelled: Bool { lock.withLock { flag } }
        func cancel() { lock.withLock { flag = true } }
    }

    /// Runs `first` and `second` at once and returns both results, or the first error. Each Git read
    /// mostly waits on a process launch, so independent reads overlap.
    static func concurrently<A, B, Failure: Error>(_ first: () throws(Failure) -> A,
                                                  _ second: () throws(Failure) -> B) throws(Failure) -> (A, B) {
        var a: Result<A, Failure>?
        var b: Result<B, Failure>?
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if index == 0 { a = Result(catching: first) } else { b = Result(catching: second) }
        }
        return (try a!.get(), try b!.get())
    }

    /// Runs Git without pagers, optional locks, or pathspec magic and captures at most `limit` bytes.
    static func run(_ cwd: String, _ args: [String], limit: Int) throws -> GitOutput {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = ["--no-pager", "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-C", cwd] + args
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        var captured = Data()
        var truncated = false
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            let remaining = limit - captured.count
            if chunk.count > remaining { truncated = true }
            captured.append(chunk.prefix(remaining))
            if truncated { if task.isRunning { task.terminate() }; break }
        }
        try? output.fileHandleForReading.close()
        task.waitUntilExit()
        return GitOutput(data: captured, status: task.terminationStatus, truncated: truncated)
    }

    /// Runs Git and decodes its output. Patch-sized reads end with a note when cut off; other reads throw.
    /// - Parameter diffExit: Accept exit status 1, which `git diff --no-index` uses for "files differ".
    /// - Throws: `DesktopError` when Git fails or a list exceeds `limit`.
    static func git(_ cwd: String, _ args: [String], diffExit: Bool = false, limit: Int = 4_000_000) throws -> String {
        let output = try run(cwd, args, limit: limit)
        guard output.truncated || output.status == 0 || (diffExit && output.status == 1) else {
            throw DesktopError("Git could not read changes in this working directory.")
        }
        let value = String(decoding: output.data, as: UTF8.self)
        if output.truncated && limit == patchLimit { return value + "\n… Additional lines omitted from preview." }
        if output.truncated { throw DesktopError("This change list is too large to display.") }
        return value
    }
}

extension String {
    /// Git output without surrounding whitespace, or nil when nothing is left.
    var trimmedGitOutput: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
