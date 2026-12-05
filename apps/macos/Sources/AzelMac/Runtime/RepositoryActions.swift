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

    static func discover(_ paths: [String]) async -> [Self] {
        var repositories: [Self] = []
        var seen = Set<String>()
        for path in paths where !Task.isCancelled {
            guard let refs = try? await WorkspaceRefs.load(at: path), seen.insert(refs.root).inserted,
                  let stats = try? await WorkspaceChanges.load(refs: refs, scope: .worktree, head: nil, base: nil) else { continue }
            let root = refs.root
            let entry = await Task.detached(priority: .utility) {
                let remote = try? git(root, ["config", "--get", "branch.\(stats.branch).remote"])
                let ref = try? git(root, ["config", "--get", "branch.\(stats.branch).merge"])
                let count = (try? git(root, ["rev-list", "--count", "@{upstream}..HEAD"])).flatMap(Int.init) ?? 0
                // Do not enumerate every staged pathname just to enable the commit button.
                let hasStaged = (try? git(root, ["diff", "--cached", "--quiet", "--exit-code"])) == nil
                return Self(root: root, branch: stats.branch, added: stats.added, removed: stats.removed,
                            changedFiles: stats.files.count, hasStaged: hasStaged, remote: remote,
                            remoteBranch: ref?.hasPrefix("refs/heads/") == true ? ref : nil,
                            ahead: count, branches: refs.local)
            }.value
            repositories.append(entry)
        }
        return repositories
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
        let current = (try? Self.git(root, ["symbolic-ref", "--short", "HEAD"])) ?? "Detached HEAD"
        guard current == branch else { throw DesktopError("The current branch changed. Reopen the repository action and try again.") }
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
