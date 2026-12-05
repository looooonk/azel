import Foundation

enum ChangeScope: String, CaseIterable { case worktree = "Working tree", branch = "Branch" }

struct WorkspaceFile: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let added: Int
    let removed: Int
    let untracked: Bool
}

struct WorkspaceChanges {
    var branch = ""
    var base: String?
    var files: [WorkspaceFile] = []
    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }

    static func load(at path: String, scope: ChangeScope) async throws -> WorkspaceChanges {
        try await Task.detached(priority: .utility) {
            let root = try git(path, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let branch = (try? git(root, ["symbolic-ref", "--quiet", "--short", "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Detached HEAD"
            let hasCommit = (try? git(root, ["rev-parse", "--verify", "HEAD"])) != nil
            let base: String?
            if scope == .branch {
                var ref = (try? git(path, ["symbolic-ref", "refs/remotes/origin/HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if ref == nil { ref = (try? git(path, ["rev-parse", "--verify", "refs/heads/main"]))?.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard let ref, !ref.isEmpty else { throw DesktopError("This repository has no default branch to compare.") }
                base = try git(path, ["merge-base", "HEAD", ref]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else { base = nil }
            let reference = base ?? (hasCommit ? "HEAD" : nil)
            let diffArgs = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", "-z"]
            let stats = try git(root, diffArgs + (reference.map { [$0] } ?? ["--cached"]) + ["--", "."])
            var files: [WorkspaceFile] = stats.split(separator: "\0").compactMap { record in
                let fields = record.split(separator: "\t", maxSplits: 2)
                guard fields.count == 3 else { return nil }
                return WorkspaceFile(path: String(fields[2]), added: Int(fields[0]) ?? 0, removed: Int(fields[1]) ?? 0, untracked: false)
            }
            let untracked = try git(root, ["ls-files", "--others", "--exclude-standard", "-z", "--full-name", "--", "."])
            files += untracked.split(separator: "\0").map { WorkspaceFile(path: String($0), added: 0, removed: 0, untracked: true) }
            return WorkspaceChanges(branch: branch, base: base, files: files.sorted { $0.path < $1.path })
        }.value
    }

    func patch(_ file: WorkspaceFile, cwd: String) async throws -> String {
        try await Task.detached(priority: .utility) {
            let root = try Self.git(cwd, ["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let args = ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
            if file.untracked {
                return try Self.git(root, args + ["--no-index", "--", "/dev/null", file.path], diffExit: true, limit: 512_000)
            }
            let reference = base ?? ((try? Self.git(root, ["rev-parse", "--verify", "HEAD"])) == nil ? "--cached" : "HEAD")
            return try Self.git(root, args + [reference, "--", file.path], limit: 512_000)
        }.value
    }

    private static func git(_ cwd: String, _ args: [String], diffExit: Bool = false, limit: Int = 4_000_000) throws -> String {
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
        guard truncated || task.terminationStatus == 0 || (diffExit && task.terminationStatus == 1) else {
            throw DesktopError("Git could not read changes in this working directory.")
        }
        let value = String(decoding: captured, as: UTF8.self)
        if truncated && limit == 512_000 { return value + "\n… Additional lines omitted from preview." }
        if truncated { throw DesktopError("This change list is too large to display.") }
        return value
    }
}
