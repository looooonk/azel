import Foundation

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
    /// Branch `origin/HEAD` points at, such as `origin/main`.
    var remoteDefault: String?
    /// Push destination of the checked-out branch, if configured.
    var currentRemote: String?
    var currentMergeRef: String?

    /// Name shown for the checked-out head.
    var headLabel: String { current ?? "HEAD" }

    // A space cannot occur in a Git ref. The suffix keeps both choices
    // unambiguous even when a local branch is also named "origin/main".
    private static let remoteSuffix = " (remote)"

    var comparisonBranches: [String] {
        let names = Set(local)
        return local + remote.map { names.contains($0) ? $0 + Self.remoteSuffix : $0 }
    }

    /// Base branch for comparing `head` (nil for the checked-out head): origin's default branch, then
    /// the head's upstream, then a local `main` or `master` other than the head itself. Other remotes,
    /// such as the original project of a fork, are never chosen implicitly.
    func defaultBase(for head: String?) -> String? {
        let name = head ?? current
        for candidate in [remoteDefault, "origin/main", "origin/master"].compactMap({ $0 }) where remote.contains(candidate) {
            return local.contains(candidate) ? candidate + Self.remoteSuffix : candidate
        }
        let candidates = [name.flatMap { upstreams[$0] }, "main", "master"]
        return candidates.lazy.compactMap { $0 }.first {
            $0 != name && (local.contains($0) || remote.contains($0) || $0.hasSuffix(Self.remoteSuffix))
        }
    }

    /// Fully qualified ref for a branch name, so a tag with the same name cannot shadow it.
    func qualified(_ branch: String) -> String {
        if branch.hasSuffix(Self.remoteSuffix) { return "refs/remotes/" + branch.dropLast(Self.remoteSuffix.count) }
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
        try read(root: repositoryRoot(at: path))
    }

    static func repositoryRoot(at path: String) throws -> String {
        let root = (try? WorkspaceChanges.git(path, ["rev-parse", "--show-toplevel"]))?
            .trimmingCharacters(in: .newlines) ?? ""
        guard !root.isEmpty else { throw DesktopError("This folder is not in a Git repository.") }
        return root
    }

    static func read(root: String) throws -> WorkspaceRefs {
        var refs = WorkspaceRefs(root: root)
        // Include the commit and destination for the current branch only.
        // This avoids four separate Git reads without inflating every record
        // in the bounded listing of a large mirror.
        let format = "%(refname)%00%(upstream)%00%(symref)"
            + "%(if)%(HEAD)%(then)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)%(end)"
        let args = ["for-each-ref", "--sort=-committerdate", "--format=" + format, "refs/heads", "refs/remotes"]
        let listing = try WorkspaceChanges.run(root, args, limit: 1_000_000)
        var lines = String(decoding: listing.data, as: UTF8.self).split(separator: "\n")
        if listing.truncated, !lines.isEmpty { lines.removeLast() }
        for line in lines {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 3 || fields.count == 6 else { continue }
            if fields[0].hasPrefix("refs/heads/") {
                let name = String(fields[0].dropFirst("refs/heads/".count))
                refs.local.append(name)
                if fields.count == 6 {
                    refs.current = name
                    refs.headCommit = String(fields[3])
                    if !fields[4].isEmpty { refs.currentRemote = String(fields[4]) }
                    if !fields[5].isEmpty { refs.currentMergeRef = String(fields[5]) }
                }
                if !fields[1].isEmpty { refs.upstreams[name] = String(fields[1]) }
            } else if fields[0].hasPrefix("refs/remotes/") {
                let name = String(fields[0].dropFirst("refs/remotes/".count))
                if fields[2].isEmpty {
                    refs.remote.append(name)
                } else if name == "origin/HEAD", fields[2].hasPrefix("refs/remotes/") {
                    refs.remoteDefault = String(fields[2].dropFirst("refs/remotes/".count))
                }
            }
        }
        // A detached HEAD or unborn branch has no current record. The
        // branch can also fall beyond the byte limit in an old checkout.
        if refs.current == nil {
            let (current, commit) = WorkspaceChanges.concurrently({
                (try? WorkspaceChanges.git(root, ["symbolic-ref", "--quiet", "HEAD"]))?.trimmedGitOutput
            }, {
                (try? WorkspaceChanges.git(root, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]))?.trimmedGitOutput
            })
            refs.headCommit = commit
            if let current, current.hasPrefix("refs/heads/") {
                let name = String(current.dropFirst("refs/heads/".count))
                refs.current = name
                if !refs.local.contains(name) { refs.local.insert(name, at: 0) }
                if listing.truncated || listing.status != 0 {
                    func tracking(_ key: String) -> String? {
                        let args = ["config", "--get", "branch.\(name).\(key)"]
                        return (try? WorkspaceChanges.git(root, args))?.trimmedGitOutput
                    }
                    refs.currentRemote = tracking("remote")
                    refs.currentMergeRef = tracking("merge")
                }
            }
        }
        let local = Set(refs.local)
        for (name, upstream) in refs.upstreams {
            if upstream.hasPrefix("refs/remotes/") {
                let target = String(upstream.dropFirst("refs/remotes/".count))
                refs.upstreams[name] = local.contains(target) ? target + remoteSuffix : target
            } else if upstream.hasPrefix("refs/heads/") {
                refs.upstreams[name] = String(upstream.dropFirst("refs/heads/".count))
            }
        }
        return refs
    }
}
