import Darwin
import Foundation

/// The Git comparison the change browser shows.
enum ChangeScope: String, CaseIterable {
    /// Every uncommitted change, staged or not, plus untracked files.
    case worktree = "Working tree"
    /// Working tree changes that are not staged yet.
    case unstaged = "Unstaged"
    /// Changes staged for the next commit.
    case staged = "Staged"
    /// Commits on the head branch since it diverged from the base branch, without uncommitted work.
    case branch = "Branch"
}

/// One changed file, identified by its path relative to the repository root.
struct WorkspaceFile: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let added: Int
    let removed: Int
    let untracked: Bool
    var binary = false

    /// Changes whenever Git reports different line counts, so a reviewed file can be un-marked.
    var signature: String { "\(added)|\(removed)|\(untracked)" }
}

/// Which two snapshots a diff compares. Revisions are resolved object IDs, so a list and the
/// patches loaded for it later agree even when a branch moves in between.
enum ChangeComparison: Equatable {
    case treeToWorktree(String)
    case indexToWorktree
    case treeToIndex(String)
    case treeToTree(String, String)

    /// Revision arguments for `git diff`.
    var revisions: [String] {
        switch self {
        case .treeToWorktree(let tree): [tree]
        case .indexToWorktree: []
        case .treeToIndex(let tree): ["--cached", tree]
        case .treeToTree(let old, let new): [old, new]
        }
    }

    /// Object name prefix of the old side, completed by appending a path.
    var oldObject: String {
        switch self {
        case .treeToWorktree(let tree), .treeToIndex(let tree), .treeToTree(let tree, _): tree + ":"
        case .indexToWorktree: ":0:"
        }
    }

    /// Object name prefix of the new side, or nil when the new side is the working tree.
    var newObject: String? {
        switch self {
        case .treeToWorktree, .indexToWorktree: nil
        case .treeToIndex: ":0:"
        case .treeToTree(_, let tree): tree + ":"
        }
    }
}

/// What the browser renders for one file.
enum FileDiff: Equatable {
    /// Unified hunks without Git's per-file header.
    case patch(String)
    /// Both sides of a PDF; nil when the file does not exist on that side.
    case pdf(before: Data?, after: Data?)
    /// A change that has no hunks to show, such as a binary file or a mode change.
    case note(String)

    /// Keeps only the hunks of a single-file `git diff`, or describes a header-only patch.
    init(patch: String) {
        var lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        if let start = lines.firstIndex(where: { $0.hasPrefix("@@") }) {
            self = .patch(lines[start...].joined(separator: "\n"))
            return
        }
        func value(_ prefix: String) -> Substring? {
            lines.first { $0.hasPrefix(prefix) }.map { $0.dropFirst(prefix.count) }
        }
        if lines.contains(where: { $0.hasPrefix("Binary files ") || $0 == "GIT binary patch" }) {
            self = .note("Binary file not shown.")
        } else if let old = value("old mode "), let new = value("new mode ") {
            self = .note("File mode changed from \(old) to \(new).")
        } else if value("new file mode") != nil {
            self = .note("Empty file added.")
        } else if value("deleted file mode") != nil {
            self = .note("Empty file deleted.")
        } else {
            self = .note("No content changes.")
        }
    }

    /// Approximate memory held by this value, for the browser's cache budget.
    var size: Int {
        switch self {
        case .patch(let text), .note(let text): text.utf8.count
        case .pdf(let before, let after): (before?.count ?? 0) + (after?.count ?? 0)
        }
    }
}

/// Branches of the repository that contains a working directory.
struct WorkspaceRefs: Equatable {
    /// Absolute path of the repository's top-level directory.
    var root: String
    /// Checked-out branch, or nil when HEAD is detached.
    var current: String?
    /// Commit at HEAD, or nil on a branch without commits.
    var headCommit: String?
    /// Local branch names, most recently committed first.
    var local: [String] = []
    /// Remote-tracking branch names such as `origin/main`, most recently committed first.
    var remote: [String] = []
    /// Upstream of each local branch that has one.
    var upstreams: [String: String] = [:]
    /// Branch a remote's HEAD points at, preferring `origin`.
    var remoteDefault: String?

    /// Name shown for the checked-out head.
    var headLabel: String { current ?? "HEAD" }

    /// Base branch for comparing `head` (nil for the checked-out head): the remote default branch,
    /// then the head's upstream, then a local `main` or `master` other than the head itself.
    func defaultBase(for head: String?) -> String? {
        let name = head ?? current
        let candidates = [remoteDefault, "origin/main", "origin/master", name.flatMap { upstreams[$0] }, "main", "master"]
        return candidates.lazy.compactMap { $0 }.first { $0 != name && (local.contains($0) || remote.contains($0)) }
    }

    /// Fully qualified ref for a branch name, so a tag with the same name cannot shadow it.
    func qualified(_ branch: String) -> String {
        if local.contains(branch) { return "refs/heads/" + branch }
        if remote.contains(branch) { return "refs/remotes/" + branch }
        return branch
    }

    /// Reads the repository root, HEAD, and branches for `path`.
    /// - Throws: `DesktopError` when `path` is not inside a Git working tree.
    static func load(at path: String) async throws -> WorkspaceRefs {
        try await WorkspaceChanges.background { try read(at: path) }
    }

    static func read(at path: String) throws -> WorkspaceRefs {
        let root = (try? WorkspaceChanges.git(path, ["rev-parse", "--show-toplevel"]))?
            .trimmingCharacters(in: .newlines) ?? ""
        guard !root.isEmpty else { throw DesktopError("This folder is not in a Git repository.") }
        var refs = WorkspaceRefs(root: root)
        refs.current = (try? WorkspaceChanges.git(root, ["symbolic-ref", "--quiet", "--short", "HEAD"]))?.trimmedValue
        refs.headCommit = (try? WorkspaceChanges.git(root, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]))?.trimmedValue
        // Most repositories have a handful of branches; the bound only protects against mirrors.
        let listing = try WorkspaceChanges.run(root, ["for-each-ref", "--sort=-committerdate",
                                                      "--format=%(refname)%00%(upstream:short)%00%(symref)",
                                                      "refs/heads", "refs/remotes"], limit: 1_000_000)
        var lines = String(decoding: listing.data, as: UTF8.self).split(separator: "\n")
        if listing.truncated, !lines.isEmpty { lines.removeLast() }
        for line in lines {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            if fields[0].hasPrefix("refs/heads/") {
                let name = String(fields[0].dropFirst("refs/heads/".count))
                refs.local.append(name)
                if !fields[1].isEmpty { refs.upstreams[name] = String(fields[1]) }
            } else if fields[0].hasPrefix("refs/remotes/") {
                let name = String(fields[0].dropFirst("refs/remotes/".count))
                if fields[2].isEmpty {
                    refs.remote.append(name)
                } else if fields[2].hasPrefix("refs/remotes/"), refs.remoteDefault == nil || name == "origin/HEAD" {
                    refs.remoteDefault = String(fields[2].dropFirst("refs/remotes/".count))
                }
            }
        }
        if let current = refs.current, !refs.local.contains(current) { refs.local.insert(current, at: 0) }
        return refs
    }
}

/// The changed files of one comparison in a repository.
struct WorkspaceChanges {
    /// Absolute repository root; every file path is relative to it.
    var root = ""
    /// Checked-out branch name, or "Detached HEAD".
    var branch = ""
    var scope = ChangeScope.worktree
    /// Head and base branch names of a branch comparison.
    var head: String?
    var base: String?
    var comparison = ChangeComparison.indexToWorktree
    var files: [WorkspaceFile] = []
    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }

    static let patchLimit = 512_000
    static let pdfLimit = 24 << 20
    private static let untrackedReadBudget = 32 << 20
    private static let diffOptions = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color"]

    /// Lists the changes of `scope` in the repository that contains `path`.
    static func load(at path: String, scope: ChangeScope, head: String? = nil, base: String? = nil) async throws -> WorkspaceChanges {
        try await background { try read(refs: WorkspaceRefs.read(at: path), scope: scope, head: head, base: base) }
    }

    /// Lists the changes of `scope` using refs that were already read.
    static func load(refs: WorkspaceRefs, scope: ChangeScope, head: String?, base: String?) async throws -> WorkspaceChanges {
        try await background { try read(refs: refs, scope: scope, head: head, base: base) }
    }

    /// - Parameters:
    ///   - head: Local branch whose commits a `.branch` comparison shows; nil for the checked-out HEAD.
    ///   - base: Branch to compare against; nil for `WorkspaceRefs.defaultBase(for:)`.
    /// - Throws: `DesktopError` when Git fails or the branches cannot be compared.
    static func read(refs: WorkspaceRefs, scope: ChangeScope, head: String?, base: String?) throws -> WorkspaceChanges {
        let root = refs.root
        var changes = WorkspaceChanges(root: root, branch: refs.current ?? "Detached HEAD", scope: scope)
        switch scope {
        case .worktree: changes.comparison = .treeToWorktree(try refs.headCommit ?? emptyTree(root))
        case .unstaged: changes.comparison = .indexToWorktree
        case .staged: changes.comparison = .treeToIndex(try refs.headCommit ?? emptyTree(root))
        case .branch:
            let headName = head ?? refs.headLabel
            guard let baseName = base ?? refs.defaultBase(for: head) else {
                throw DesktopError("Choose a base branch to compare with \(headName).")
            }
            guard let headCommit = try head.map({ try resolve($0, refs: refs) }) ?? refs.headCommit else {
                throw DesktopError("\(headName) has no commits yet.")
            }
            let baseCommit = try resolve(baseName, refs: refs)
            guard let fork = (try? git(root, ["merge-base", baseCommit, headCommit]))?.trimmedValue else {
                throw DesktopError("\(headName) and \(baseName) share no history.")
            }
            changes.head = headName
            changes.base = baseName
            changes.comparison = .treeToTree(fork, headCommit)
        }
        var files = parseNumstat(try git(root, diffOptions + ["--numstat", "-z"] + changes.comparison.revisions + ["--"]))
        if scope == .worktree {
            // A path removed from the index but kept on disk is both deleted and untracked; keep the tracked entry.
            let tracked = Set(files.map(\.path))
            files += try untracked(in: root).filter { !tracked.contains($0.path) }
        }
        changes.files = files.sorted { treeOrder($0.path, $1.path) }
        return changes
    }

    /// Loads what the browser shows for `file`: its hunks, both PDF sides, or a note.
    func diff(for file: WorkspaceFile) async throws -> FileDiff {
        let changes = self
        return try await Self.background { try changes.readDiff(file) }
    }

    func readDiff(_ file: WorkspaceFile) throws -> FileDiff {
        if file.path.lowercased().hasSuffix(".pdf") {
            do {
                let before = file.untracked ? nil : try blob(comparison.oldObject + file.path)
                let after = try comparison.newObject.map { try blob($0 + file.path) }
                    ?? Self.readRegularFile(URL(fileURLWithPath: root).appendingPathComponent(file.path), limit: Self.pdfLimit)
                return .pdf(before: before, after: after)
            } catch is FileTooLarge {
                return .note("This PDF is too large to compare.")
            }
        }
        let arguments = file.untracked
            ? Self.diffOptions + ["--no-index", "--", "/dev/null", file.path]
            : Self.diffOptions + comparison.revisions + ["--", file.path]
        return FileDiff(patch: try Self.git(root, arguments, diffExit: file.untracked, limit: Self.patchLimit))
    }

    /// Parses `git diff --numstat -z` output without renames.
    static func parseNumstat(_ output: String) -> [WorkspaceFile] {
        output.split(separator: "\0").compactMap { record in
            let fields = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, !fields[2].isEmpty else { return nil }
            return WorkspaceFile(path: String(fields[2]), added: Int(fields[0]) ?? 0, removed: Int(fields[1]) ?? 0,
                                 untracked: false, binary: fields[0] == "-")
        }
    }

    /// Orders paths like a file tree: at each level, folders come before files, then names sort bytewise.
    static func treeOrder(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: "/", omittingEmptySubsequences: false)
        let right = rhs.split(separator: "/", omittingEmptySubsequences: false)
        for index in 0..<min(left.count, right.count) where left[index] != right[index] {
            let leftFolder = index < left.count - 1, rightFolder = index < right.count - 1
            if leftFolder != rightFolder { return leftFolder }
            return left[index].utf8.lexicographicallyPrecedes(right[index].utf8)
        }
        return left.count < right.count
    }

    /// Counts the lines of a regular file the way `git diff --numstat` does, reading at most `budget` bytes.
    /// A file with a NUL byte in its first 8000 bytes is binary, matching Git's heuristic.
    static func countLines(at url: URL, budget: inout Int) -> (lines: Int, binary: Bool) {
        var info = stat()
        guard budget > 0, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let handle = try? FileHandle(forReadingFrom: url) else { return (0, false) }
        defer { try? handle.close() }
        let cap = min(budget, 4 << 20)
        var lines = 0, read = 0, last: UInt8 = 10
        while read < cap, let chunk = try? handle.read(upToCount: min(64 << 10, cap - read)), !chunk.isEmpty {
            if read == 0, chunk.prefix(8000).contains(0) {
                budget -= chunk.count
                return (0, true)
            }
            chunk.withUnsafeBytes { bytes in for byte in bytes where byte == 10 { lines += 1 } }
            last = chunk[chunk.endIndex - 1]
            read += chunk.count
        }
        budget -= read
        return (lines + (last == 10 ? 0 : 1), false)
    }

    private static func untracked(in root: String) throws -> [WorkspaceFile] {
        // A huge unignored folder should not hide the tracked changes, so keep the listed prefix.
        let listing = try run(root, ["ls-files", "--others", "--exclude-standard", "-z", "--full-name"], limit: 1_000_000)
        guard listing.truncated || listing.status == 0 else { throw DesktopError("Git could not list untracked files.") }
        var paths = String(decoding: listing.data, as: UTF8.self).split(separator: "\0")
        if listing.truncated, !paths.isEmpty { paths.removeLast() }
        var budget = untrackedReadBudget
        let base = URL(fileURLWithPath: root, isDirectory: true)
        return paths.map { path in
            let (lines, binary) = countLines(at: base.appendingPathComponent(String(path)), budget: &budget)
            return WorkspaceFile(path: String(path), added: lines, removed: 0, untracked: true, binary: binary)
        }
    }

    private static func emptyTree(_ root: String) throws -> String {
        guard let tree = try git(root, ["hash-object", "-t", "tree", "/dev/null"]).trimmedValue else {
            throw DesktopError("Git could not read this repository.")
        }
        return tree
    }

    private static func resolve(_ branch: String, refs: WorkspaceRefs) throws -> String {
        let ref = refs.qualified(branch)
        guard !ref.hasPrefix("-"),
              let commit = (try? git(refs.root, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"]))?.trimmedValue else {
            throw DesktopError("Git could not find \(branch).")
        }
        return commit
    }

    /// Contents of a blob such as `HEAD:path`, or nil when that side has no such file.
    private func blob(_ object: String) throws -> Data? {
        let output = try Self.run(root, ["cat-file", "blob", object], limit: Self.pdfLimit)
        if output.truncated { throw FileTooLarge() }
        return output.status == 0 ? output.data : nil
    }

    private static func readRegularFile(_ url: URL, limit: Int) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        if data.count > limit { throw FileTooLarge() }
        return data
    }

    private struct FileTooLarge: Error {}
}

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

private extension String {
    /// The string without surrounding whitespace, or nil when nothing is left.
    var trimmedValue: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
