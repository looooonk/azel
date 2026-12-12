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
    /// Identifies the contents of both sides: Git object IDs, plus size and change times of a working
    /// tree file. Content that could not be identified gets a unique value, so it never matches.
    var fingerprint = ""

    /// Identity of this exact change; a review recorded for one signature does not carry over to another.
    var signature: String { "\(added)|\(removed)|\(untracked)|\(fingerprint)" }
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
            guard let fork = (try? git(root, ["merge-base", baseCommit, headCommit]))?.trimmedGitOutput else {
                throw DesktopError("\(headName) and \(baseName) share no history.")
            }
            changes.head = headName
            changes.base = baseName
            changes.comparison = .treeToTree(fork, headCommit)
        }
        let revisions = changes.comparison.revisions + ["--"]
        let (listing, untracked) = try concurrently({
            try git(root, diffOptions + ["--raw", "--numstat", "--no-abbrev", "-z"] + revisions, limit: 16_000_000)
        }, {
            scope == .worktree ? try Self.untracked(in: root) : []
        })
        let (listed, objects) = parseListing(listing)
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        let worktree = changes.comparison.newObject == nil
        var files = listed.map { listed in
            var file = listed
            // A working tree side has no object ID until it is staged, so its file status stands in.
            let contents = worktree ? statFingerprint(directory.appendingPathComponent(file.path)) : ""
            file.fingerprint = (objects[file.path] ?? UUID().uuidString) + "|" + contents
            return file
        }
        // A path removed from the index but kept on disk is both deleted and untracked; keep the tracked entry.
        let tracked = Set(files.map(\.path))
        files += untracked.filter { !tracked.contains($0.path) }
        changes.files = files.sorted { treeOrder($0.path, $1.path) }
        return changes
    }

    /// Loads what the browser shows for `file`: its hunks, both PDF sides, or a note.
    func diff(for file: WorkspaceFile) async throws -> FileDiff {
        let changes = self
        return try await Self.background { try changes.readDiff(file) }
    }

    func readDiff(_ file: WorkspaceFile) throws -> FileDiff {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(file.path)
        if file.untracked, (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            return .note("This folder is a separate Git repository.")
        }
        if file.path.lowercased().hasSuffix(".pdf") {
            do {
                let before = file.untracked ? nil : try blob(comparison.oldObject + file.path)
                let after = try comparison.newObject.map { try blob($0 + file.path) }
                    ?? Self.readRegularFile(url, limit: Self.pdfLimit)
                return .pdf(before: before, after: after)
            } catch is FileTooLarge {
                return .note("This PDF is too large to compare.")
            }
        }
        // Numstat already marks binary files; skipping Git here also avoids parsing localized messages.
        if file.binary { return .note("Binary file not shown.") }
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

    /// Parses `git diff --raw --numstat -z` output without renames, which lists every raw record first.
    static func parseListing(_ output: String) -> (files: [WorkspaceFile], objects: [String: String]) {
        let utf8 = output.utf8
        var numstat = utf8.startIndex
        // Each raw record is a header starting with a colon, then a path.
        while numstat < utf8.endIndex, utf8[numstat] == UInt8(ascii: ":"),
              let header = utf8[numstat...].firstIndex(of: 0),
              let path = utf8[utf8.index(after: header)...].firstIndex(of: 0) {
            numstat = utf8.index(after: path)
        }
        return (parseNumstat(String(output[numstat...])), parseRaw(String(output[..<numstat])))
    }

    /// Maps each path of `git diff --raw -z` output without renames to its modes, object IDs, and status.
    static func parseRaw(_ output: String) -> [String: String] {
        var objects: [String: String] = [:]
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).makeIterator()
        while let meta = fields.next(), meta.hasPrefix(":"), let path = fields.next() {
            objects[String(path)] = String(meta.dropFirst())
        }
        return objects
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
            if read == 0, WorkspaceText.containsNUL(chunk.prefix(8000)) {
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

    /// Size plus modification and status-change times of a working tree path, without reading it.
    /// Any write changes the change time, so equal values mean the contents were not touched.
    static func statFingerprint(_ url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? "missing" : UUID().uuidString }
        let modified = info.st_mtimespec, changed = info.st_ctimespec
        return "\(info.st_mode):\(info.st_size):\(modified.tv_sec).\(modified.tv_nsec):\(changed.tv_sec).\(changed.tv_nsec)"
    }

    private static func untracked(in root: String) throws -> [WorkspaceFile] {
        // A huge unignored folder should not hide the tracked changes, so keep the listed prefix.
        let listing = try run(root, ["ls-files", "--others", "--exclude-standard", "-z", "--full-name"], limit: 1_000_000)
        guard listing.truncated || listing.status == 0 else { throw DesktopError("Git could not list untracked files.") }
        var paths = String(decoding: listing.data, as: UTF8.self).split(separator: "\0")
        if listing.truncated, !paths.isEmpty { paths.removeLast() }
        var budget = untrackedReadBudget
        let base = URL(fileURLWithPath: root, isDirectory: true)
        return paths.map { listed in
            // A nested repository is listed once, as a folder with a trailing slash.
            let path = String(listed.hasSuffix("/") ? listed.dropLast() : listed)
            let url = base.appendingPathComponent(path)
            let (lines, binary) = countLines(at: url, budget: &budget)
            return WorkspaceFile(path: path, added: lines, removed: 0, untracked: true, binary: binary,
                                 fingerprint: statFingerprint(url))
        }
    }

    private static func emptyTree(_ root: String) throws -> String {
        guard let tree = try git(root, ["hash-object", "-t", "tree", "/dev/null"]).trimmedGitOutput else {
            throw DesktopError("Git could not read this repository.")
        }
        return tree
    }

    private static func resolve(_ branch: String, refs: WorkspaceRefs) throws -> String {
        let ref = refs.qualified(branch)
        guard !ref.hasPrefix("-"),
              let commit = (try? git(refs.root, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"]))?.trimmedGitOutput else {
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
