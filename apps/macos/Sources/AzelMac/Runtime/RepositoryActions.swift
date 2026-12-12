import Darwin
import Foundation

struct DesktopRepository: Identifiable, Equatable {
    var id: String { root }
    var name: String { URL(fileURLWithPath: root).lastPathComponent }
    let root: String
    let branch: String
    let added: Int
    let removed: Int
    let changedFiles: Int
    let hasStaged: Bool
    let remote: String?
    let remoteBranch: String?
    let ahead: Int
    let branches: [String]

    /// The repositories that contain `paths`, in order, once each.
    static func discover(_ paths: [String]) async -> [Self] {
        // Each repository takes about a dozen Git launches, so read them all at once.
        var seen = Set<String>()
        let roots = await concurrentMap(paths) { try? await WorkspaceRefs.load(at: $0) }
            .compactMap { $0 }.filter { seen.insert($0.root).inserted }
        return await concurrentMap(roots) { await read($0) }.compactMap { $0 }
    }

    private static func read(_ refs: WorkspaceRefs) async -> Self? {
        guard let stats = try? await WorkspaceChanges.load(refs: refs, scope: .worktree, head: nil, base: nil) else { return nil }
        let root = refs.root
        return await Task.detached(priority: .utility) {
            let ((remote, ref), (count, hasStaged)) = WorkspaceChanges.concurrently({
                (try? git(root, ["config", "--get", "branch.\(stats.branch).remote"]),
                 try? git(root, ["config", "--get", "branch.\(stats.branch).merge"]))
            }, {
                ((try? git(root, ["rev-list", "--count", "@{upstream}..HEAD"])).flatMap(Int.init) ?? 0,
                 // Do not enumerate every staged pathname just to enable the commit button.
                 (try? git(root, ["diff", "--cached", "--quiet", "--exit-code"])) == nil)
            })
            return Self(root: root, branch: stats.branch, added: stats.added, removed: stats.removed,
                        changedFiles: stats.files.count, hasStaged: hasStaged, remote: remote,
                        remoteBranch: ref?.hasPrefix("refs/heads/") == true ? ref : nil,
                        ahead: count, branches: refs.local)
        }.value
    }

    /// `transform` of each element, run concurrently, in the elements' order.
    private static func concurrentMap<T: Sendable, R: Sendable>(_ items: [T], _ transform: @escaping @Sendable (T) async -> R) async -> [R] {
        await withTaskGroup(of: (Int, R).self) { group in
            for (index, item) in items.enumerated() { group.addTask { (index, await transform(item)) } }
            var results = [R?](repeating: nil, count: items.count)
            for await (index, result) in group { results[index] = result }
            return results.map { $0! }
        }
    }

    var canPush: Bool {
        ahead > 0 && remote?.isEmpty == false && remote != "." && remoteBranch != nil
    }

    func commit(message: String, includeAll: Bool) async throws {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DesktopError("Enter a commit message.") }
        try await Task.detached {
            try ensureBranch()
            if includeAll { _ = try Self.git(root, ["add", "--all", "--", "."]) }
            _ = try Self.git(root, ["commit", "-m", text])
        }.value
    }

    func push() async throws {
        guard canPush, let remote, let remoteBranch else { throw DesktopError("This branch has no commits ready to push.") }
        try await Task.detached {
            try ensureBranch()
            _ = try Self.git(root, ["push", "--", remote, "HEAD:" + remoteBranch])
        }.value
    }

    func switchTo(_ name: String) async throws {
        guard branches.contains(name), name != branch else { return }
        try await Task.detached {
            try ensureBranch()
            _ = try Self.git(root, ["switch", "--", name])
        }.value
    }

    private func ensureBranch() throws {
        // A terminal or another window can change HEAD while this confirmation is open.
        let result = try WorkspaceChanges.run(root, ["symbolic-ref", "--quiet", "HEAD"], limit: 16_384)
        let current = String(decoding: result.data, as: UTF8.self).trimmedGitOutput
        let unchanged = branch == "Detached HEAD"
            ? result.status == 1
            : result.status == 0 && current == "refs/heads/" + branch
        guard unchanged else { throw DesktopError("The current branch changed. Reopen the repository action and try again.") }
    }

    private static func git(_ cwd: String, _ args: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-pager", "-C", cwd] + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_EDITOR"] = "true"
        process.environment = env
        try process.run()
        // A credential helper or Git hook may wait for a terminal that a Finder-launched app lacks.
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120, execute: deadline)
        defer { deadline.cancel() }
        var retained = Data()
        // A hook may start a background process that inherits stdout. Stop reading once Git
        // exits and the pipe drains, even if that child keeps its file descriptor open.
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let readiness = poll(&descriptor, 1, 150)
            if readiness < 0 {
                if errno == EINTR { continue }
                break
            }
            if readiness == 0 {
                if !process.isRunning { break }
                continue
            }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            retained.append(chunk.prefix(max(0, 256_000 - retained.count)))
        }
        try? output.fileHandleForReading.close()
        process.waitUntilExit()
        let message = String(decoding: retained, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if process.terminationReason == .uncaughtSignal {
            throw DesktopError("Git stopped before completing the operation. Refresh the repository to check its state.")
        }
        guard process.terminationStatus == 0 else {
            throw DesktopError(message.isEmpty ? "Git could not complete the operation." : message)
        }
        return message
    }
}
