import AppKit
import Foundation
import SwiftUI
import Vision
import XCTest
@testable import AzelMac

final class WorkspaceChangesTests: XCTestCase {
    private var base: URL!
    private var repo: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        repo = base.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    func testNumstatKeepsTabsInPathsAndMarksBinaryFiles() {
        let output = "3\t1\tsrc/a b.swift\0-\t-\tassets/logo.png\0" + "0\t2\tname\twith tab.txt\0"
        XCTAssertEqual(WorkspaceChanges.parseNumstat(output), [
            WorkspaceFile(path: "src/a b.swift", added: 3, removed: 1, untracked: false),
            WorkspaceFile(path: "assets/logo.png", added: 0, removed: 0, untracked: false, binary: true),
            WorkspaceFile(path: "name\twith tab.txt", added: 0, removed: 2, untracked: false),
        ])
    }

    func testTreeOrderListsFoldersBeforeFilesAtEachLevel() {
        // The order the recording shows for the solutions folder.
        let expected = ["Solutions/problems/q1/q1.tex", "Solutions/problems/q1/q1_a.tex", "Solutions/problems/q2/q2_a.tex",
                        "Solutions/main.pdf", "Solutions.pdf", "notes.txt"]
        XCTAssertEqual(expected.reversed().sorted(by: WorkspaceChanges.treeOrder), expected)
    }

    func testPatchKeepsOnlyHunksAndDescribesHeaderOnlyChanges() {
        let patch = "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n one\n+two\n"
        XCTAssertEqual(FileDiff(patch: patch), .patch("@@ -1 +1,2 @@\n one\n+two"))
        XCTAssertEqual(FileDiff(patch: "diff --git a/i.png b/i.png\nindex 1..2\nBinary files a/i.png and b/i.png differ\n"),
                       .note("Binary file not shown."))
        XCTAssertEqual(FileDiff(patch: "diff --git a/run b/run\nold mode 100644\nnew mode 100755\n"),
                       .note("File mode changed from 100644 to 100755."))
        XCTAssertEqual(FileDiff(patch: "diff --git a/e b/e\nnew file mode 100644\nindex 0000000..e69de29\n"),
                       .note("Empty file added."))
        XCTAssertEqual(FileDiff(patch: ""), .note("No content changes."))
        let minified = "@@ -1 +1 @@\n+" + String(repeating: "a", count: 5_000)
        XCTAssertEqual(FileDiff(patch: minified), .patch("@@ -1 +1 @@\n+" + String(repeating: "a", count: 3_999) + " …"))
    }

    func testGitLinesKeepEmptyRecordsAndOnlyStripPairedCarriageReturns() {
        let patch = "\n+東京\r\n-👩🏽‍💻\r\r\n\u{301}one\u{2028}two\n\nlast\r"
        XCTAssertEqual(patch.gitLines, ["", "+東京", "-👩🏽‍💻\r", "\u{301}one\u{2028}two", "", "last\r"])
        XCTAssertEqual("\r\n".gitLines, ["", ""])
        XCTAssertEqual("".gitLines, [""])
    }

    func testLongWindowsPatchLimitsEachLineIndependently() throws {
        let rows = (0..<500).map { "+line \($0) remains visible" }
        let patch = "@@ -0,0 +1,500 @@\n" + rows.joined(separator: "\r\n") + "\r\n"
        guard case .patch(let shown) = FileDiff(patch: patch) else { return XCTFail("Missing hunks") }
        let parsed = PatchLines(shown, split: true)
        XCTAssertEqual(parsed.rows.count, rows.count)
        XCTAssertEqual(parsed.rows.last, .lines(old: nil, new: .init(number: 500, text: "line 499 remains visible"), changed: true))
        let multibyte = "@@ -1 +1 @@\n+" + String(repeating: "字", count: 1_500)
        XCTAssertEqual(FileDiff(patch: multibyte), .patch(multibyte))
    }

    func testCombinedListingSeparatesRawRecordsFromCounts() {
        let one = String(repeating: "1", count: 40), zero = String(repeating: "0", count: 40)
        // A raw path with tabs must not read as a count record.
        let output = ":100644 100644 \(one) \(zero) M\0a\tb\tc.txt\0:100644 000000 \(one) \(zero) D\0:odd\0"
            + "2\t1\ta\tb\tc.txt\0" + "0\t4\t:odd\0"
        let (files, objects) = WorkspaceChanges.parseListing(output)
        XCTAssertEqual(files, [
            WorkspaceFile(path: "a\tb\tc.txt", added: 2, removed: 1, untracked: false),
            WorkspaceFile(path: ":odd", added: 0, removed: 4, untracked: false),
        ])
        XCTAssertEqual(objects, ["a\tb\tc.txt": "100644 100644 \(one) \(zero) M", ":odd": "100644 000000 \(one) \(zero) D"])
        XCTAssertTrue(WorkspaceChanges.parseListing("").files.isEmpty)
    }

    func testRawOutputMapsPathsToObjectIDs() {
        let output = ":100644 100644 \(String(repeating: "1", count: 40)) \(String(repeating: "0", count: 40)) M\0a b.txt\0"
            + ":000000 100644 \(String(repeating: "0", count: 40)) \(String(repeating: "2", count: 40)) A\0new\tfile\0"
        XCTAssertEqual(WorkspaceChanges.parseRaw(output), [
            "a b.txt": "100644 100644 \(String(repeating: "1", count: 40)) \(String(repeating: "0", count: 40)) M",
            "new\tfile": "000000 100644 \(String(repeating: "0", count: 40)) \(String(repeating: "2", count: 40)) A",
        ])
    }

    func testSignaturesFollowContentEvenWhenLineCountsStayTheSame() async throws {
        try initRepository()
        let a = repo.appendingPathComponent("a.txt"), b = repo.appendingPathComponent("b.txt")
        let c = repo.appendingPathComponent("c.txt"), document = repo.appendingPathComponent("doc.pdf")
        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        func load(_ scope: ChangeScope) async throws -> [WorkspaceFile] {
            try await WorkspaceChanges.load(at: repo.path, scope: scope, base: scope == .branch ? "base" : nil).files
        }
        func assertSameCountsNewSignatures(_ before: [WorkspaceFile], _ after: [WorkspaceFile], _ scope: ChangeScope) {
            XCTAssertEqual(before.map(\.counted), after.map(\.counted), "\(scope) line counts")
            for (old, new) in zip(before, after) { XCTAssertNotEqual(old.signature, new.signature, "\(scope) \(new.path)") }
        }
        try write("one\n", a)
        try write("b\n", b)
        try write("%PDF-1.4\n\0one\n%%EOF", document)
        try git(["add", "."])
        try git(["commit", "-qm", "A"])
        try git(["branch", "base"])
        try write("one\ntwo\n", a)
        try git(["commit", "-qam", "B"])
        let branchBefore = try await load(.branch)
        try write("one\nTwo\n", a)
        try git(["commit", "-qa", "--amend", "-m", "B"])
        let branchAfter = try await load(.branch)
        assertSameCountsNewSignatures(branchBefore, branchAfter, .branch)

        try write("one\nTwo\nthree\n", a)
        try write("b\nstaged\n", b)
        try git(["add", "b.txt"])
        try write("x\ny", c)
        try write("%PDF-1.4\n\0two\n%%EOF", document)
        let before = try await load(.worktree)
        let reread = try await load(.worktree)
        XCTAssertEqual(before.map(\.signature), reread.map(\.signature), "Reading unchanged contents keeps every review.")
        XCTAssertEqual(before.map(\.path), ["a.txt", "b.txt", "c.txt", "doc.pdf"])
        let stagedBefore = try await load(.staged)
        try write("one\nTwo\nThree\n", a)
        try write("b\nStaged\n", b)
        try git(["add", "b.txt"])
        try write("x\nz", c)
        try write("%PDF-1.4\n\0six\n%%EOF", document)
        let after = try await load(.worktree)
        let stagedAfter = try await load(.staged)
        assertSameCountsNewSignatures(before, after, .worktree)
        assertSameCountsNewSignatures(stagedBefore, stagedAfter, .staged)
    }

    @MainActor
    func testBranchChoicesIncludeOlderRefsAndDisambiguateTheRemote() async throws {
        try makeFeatureRepository()
        try git(["tag", "feature"])
        // Deliberately give the local and remote-tracking branches different tips.
        try git(["branch", "origin/main", "HEAD"])
        let updates = (0..<310).map { "create refs/heads/extra-\($0) HEAD\n" }.joined()
        try git(["update-ref", "--stdin"], input: updates)
        let model = ChangeBrowserModel(cwd: repo.path)
        model.reload()
        try await waitUntil { model.refs != nil && model.changes != nil }
        let refs = try XCTUnwrap(model.refs)
        XCTAssertEqual(refs.current, "feature")
        XCTAssertEqual(model.headChoices.count, refs.local.count)
        XCTAssertEqual(model.baseChoices.count, refs.local.count - 1 + refs.remote.count)
        XCTAssertEqual(Set(model.baseChoices).count, model.baseChoices.count)
        XCTAssertEqual(refs.qualified("origin/main"), "refs/heads/origin/main")
        let base = try XCTUnwrap(refs.defaultBase(for: nil))
        XCTAssertEqual(refs.qualified(base), "refs/remotes/origin/main")
        XCTAssertTrue(model.baseChoices.contains(base))
        let changes = try await WorkspaceChanges.load(refs: refs, scope: .branch, head: nil, base: nil)
        XCTAssertEqual(changes.files.map(\.path), ["docs/b.txt", "a.txt"])
    }

    func testDetachedHeadAndLocalUpstream() async throws {
        try makeFeatureRepository()
        try git(["branch", "--set-upstream-to=main", "feature"])
        let tracked = await DesktopRepository.discover([repo.path])
        let current = try XCTUnwrap(tracked.first)
        XCTAssertEqual(current.branch, "feature")
        XCTAssertTrue(current.hasStaged)
        XCTAssertEqual(current.ahead, 1)
        XCTAssertFalse(current.canPush)
        try git(["switch", "--detach", "HEAD"])
        let refs = try await WorkspaceRefs.load(at: repo.path)
        XCTAssertNil(refs.current)
        XCTAssertNotNil(refs.headCommit)
        let detached = await DesktopRepository.discover([repo.path])
        XCTAssertEqual(detached.first?.branch, "Detached HEAD")
        XCTAssertEqual(detached.first?.changedFiles, 3)
        XCTAssertEqual(detached.first?.canPush, false)
    }

    func testRepositorySummaryPerformance() async throws {
        guard ProcessInfo.processInfo.environment["AZEL_PERF"] == "1" else { throw XCTSkip("Opt-in performance test") }
        try makeFeatureRepository()
        try git(["branch", "--set-upstream-to=origin/main", "feature"])
        let nested = repo.appendingPathComponent("docs").path
        for paths in [[repo.path], [repo.path, repo.path, nested]] {
            var times = [Double]()
            for _ in 0..<9 {
                let start = ContinuousClock.now
                let repositories = await DesktopRepository.discover(paths)
                let elapsed = (ContinuousClock.now - start).components
                times.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                XCTAssertEqual(repositories.count, 1)
                XCTAssertEqual(repositories.first?.canPush, true)
                XCTAssertEqual(repositories.first?.changedFiles, 3)
            }
            print(String(format: "PERF repository summary %d roots median %.2f ms", paths.count, times.sorted()[4]))
        }
    }

    func testDefaultBaseNeverPicksAnotherRemoteImplicitly() {
        let refs = WorkspaceRefs(root: "/repo", current: "main", headCommit: "c0ffee", local: ["main", "feature", "topic"],
                                 remote: ["upstream/main", "origin/feature"], upstreams: ["feature": "origin/feature"])
        XCTAssertNil(refs.defaultBase(for: nil), "A fork's original project is not a default base.")
        XCTAssertEqual(refs.defaultBase(for: "feature"), "origin/feature")
        XCTAssertEqual(refs.defaultBase(for: "topic"), "main")
        XCTAssertEqual(refs.qualified("feature"), "refs/heads/feature")
        XCTAssertEqual(refs.qualified("upstream/main"), "refs/remotes/upstream/main")
    }

    func testLineCountsMatchGitAndDetectBinaryFiles() throws {
        let text = repo.appendingPathComponent("text.txt"), binary = repo.appendingPathComponent("blob.bin")
        try Data("x\ny".utf8).write(to: text)
        try Data([0x89, 0x50, 0x00, 0x0a]).write(to: binary)
        var budget = 1_000
        XCTAssertTrue(WorkspaceChanges.countLines(at: text, budget: &budget) == (2, false))
        XCTAssertTrue(WorkspaceChanges.countLines(at: binary, budget: &budget) == (0, true))
        XCTAssertEqual(budget, 1_000 - 3 - 4)
        var spent = 0
        XCTAssertTrue(WorkspaceChanges.countLines(at: text, budget: &spent) == (0, false), "No budget means no read.")
    }

    func testScopesSeparateUncommittedStagedUnstagedAndBranchChanges() async throws {
        try makeFeatureRepository()
        let refs = try await WorkspaceRefs.load(at: repo.appendingPathComponent("docs").path)
        XCTAssertEqual(refs.current, "feature")
        XCTAssertEqual(Set(refs.local), ["main", "feature"])
        XCTAssertEqual(refs.remote, ["origin/main"])
        XCTAssertEqual(refs.remoteDefault, "origin/main")
        XCTAssertEqual(refs.upstreams, ["main": "origin/main"])
        XCTAssertEqual(refs.defaultBase(for: nil), "origin/main")

        func files(_ scope: ChangeScope, head: String? = nil, base: String? = nil) async throws -> [WorkspaceFile] {
            try await WorkspaceChanges.load(refs: refs, scope: scope, head: head, base: base).files.map(\.counted)
        }
        let committed = [WorkspaceFile(path: "docs/b.txt", added: 1, removed: 0, untracked: false),
                         WorkspaceFile(path: "a.txt", added: 1, removed: 0, untracked: false)]
        let worktreeFiles = try await files(.worktree)
        XCTAssertEqual(worktreeFiles, committed + [WorkspaceFile(path: "c.txt", added: 2, removed: 0, untracked: true)])
        let unstagedFiles = try await files(.unstaged)
        XCTAssertEqual(unstagedFiles, [WorkspaceFile(path: "a.txt", added: 1, removed: 0, untracked: false)])
        let stagedFiles = try await files(.staged)
        XCTAssertEqual(stagedFiles, [WorkspaceFile(path: "docs/b.txt", added: 1, removed: 0, untracked: false)])

        // Branch compares only the head commit with its fork point; uncommitted work stays out.
        let branch = try await WorkspaceChanges.load(refs: refs, scope: .branch, head: nil, base: nil)
        XCTAssertEqual(branch.files.map(\.counted), committed)
        XCTAssertEqual([branch.head, branch.base], ["feature", "origin/main"])
        let mainFiles = try await files(.branch, head: "main", base: "feature")
        XCTAssertEqual(mainFiles, [])

        let worktree = try await WorkspaceChanges.load(at: repo.path, scope: .worktree)
        let staged = try await WorkspaceChanges.load(at: repo.path, scope: .staged)
        let a = try XCTUnwrap(worktree.files.first { $0.path == "a.txt" })
        let untracked = try XCTUnwrap(worktree.files.first { $0.untracked })
        let staging = try XCTUnwrap(staged.files.first)
        let worktreePatch = try await worktree.diff(for: a)
        let untrackedPatch = try await worktree.diff(for: untracked)
        let branchPatch = try await branch.diff(for: a)
        let stagedPatch = try await staged.diff(for: staging)
        XCTAssertEqual(worktreePatch, .patch("@@ -1,2 +1,3 @@\n one\n two\n+three"))
        XCTAssertEqual(untrackedPatch, .patch("@@ -0,0 +1,2 @@\n+x\n+y\n\\ No newline at end of file"))
        XCTAssertEqual(branchPatch, .patch("@@ -1 +1,2 @@\n one\n+two"))
        XCTAssertEqual(stagedPatch, .patch("@@ -1 +1,2 @@\n b\n+staged"))
    }

    func testPDFSidesComeFromHistoryIndexAndWorkingTree() async throws {
        try initRepository()
        let old = Data("%PDF-1.4\nold\n%%EOF".utf8), staged = Data("%PDF-1.4\nstaged\n%%EOF".utf8)
        let current = Data("%PDF-1.4\ncurrent\n%%EOF".utf8)
        let pdf = repo.appendingPathComponent("Main.PDF")
        try old.write(to: pdf)
        try git(["add", "."])
        try git(["commit", "-qm", "Add document"])
        try staged.write(to: pdf)
        try git(["add", "Main.PDF"])
        try current.write(to: pdf)
        try Data("%PDF-1.4\nnew\n%%EOF".utf8).write(to: repo.appendingPathComponent("new.pdf"))

        let worktree = try await WorkspaceChanges.load(at: repo.path, scope: .worktree)
        let unstaged = try await WorkspaceChanges.load(at: repo.path, scope: .unstaged)
        let index = try await WorkspaceChanges.load(at: repo.path, scope: .staged)
        let tracked = try XCTUnwrap(worktree.files.first { $0.path == "Main.PDF" })
        let added = try XCTUnwrap(worktree.files.first { $0.path == "new.pdf" })
        let worktreeSides = try await worktree.diff(for: tracked)
        let unstagedSides = try await unstaged.diff(for: tracked)
        let stagedSides = try await index.diff(for: tracked)
        let addedSides = try await worktree.diff(for: added)
        XCTAssertEqual(worktreeSides, .pdf(before: old, after: current))
        XCTAssertEqual(unstagedSides, .pdf(before: staged, after: current))
        XCTAssertEqual(stagedSides, .pdf(before: old, after: staged))
        XCTAssertEqual(addedSides, .pdf(before: nil, after: Data("%PDF-1.4\nnew\n%%EOF".utf8)))
    }

    @MainActor
    func testOffscreenPDFComparisonsStayWithinTheCacheBudget() async throws {
        try initRepository()
        for index in 0..<5 {
            let url = repo.appendingPathComponent("change-\(index).pdf")
            try Data("%PDF-1.4\n".utf8).write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 20 << 20)
            try file.close()
        }
        let model = ChangeBrowserModel(cwd: repo.path)
        model.reload()
        try await waitUntil { model.changes != nil }
        let files = try XCTUnwrap(model.changes?.files)
        XCTAssertEqual(files.count, 5)
        for file in files { await model.loadDiff(file) }
        let bytes = model.diffs.values.reduce(0) { $0 + $1.size }
        print("PERF retained PDF bytes \(bytes)")
        XCTAssertLessThanOrEqual(bytes, ChangeBrowserModel.diffBudget)
        XCTAssertNil(model.diffs[files[0].path])
        XCTAssertEqual(model.diffs[files[4].path]?.size, 20 << 20)

        for file in files { model.beginViewing(file.path) }
        model.beginViewing(files[1].path)
        await model.loadDiff(files[0])
        XCTAssertEqual(model.diffs.count, files.count)
        model.endViewing(files[1].path)
        XCTAssertNotNil(model.diffs[files[1].path], "Another window is still showing the diff")
        model.endViewing(files[1].path)
        XCTAssertNil(model.diffs[files[1].path])
        XCTAssertNotNil(model.diffs[files[0].path])
    }

    func testRepositoryWithoutCommitsAndFolderWithoutRepository() async throws {
        do {
            _ = try await WorkspaceRefs.load(at: repo.path)
            XCTFail("A plain folder has no repository.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This folder is not in a Git repository.")
        }
        try initRepository()
        try "first\n".write(to: repo.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        try git(["add", "x.txt"])
        let expected = [WorkspaceFile(path: "x.txt", added: 1, removed: 0, untracked: false)]
        let staged = try await WorkspaceChanges.load(at: repo.path, scope: .staged)
        let worktree = try await WorkspaceChanges.load(at: repo.path, scope: .worktree)
        XCTAssertEqual(staged.files.map(\.counted), expected)
        XCTAssertEqual(worktree.files.map(\.counted), expected)
        XCTAssertEqual(worktree.branch, "main")
        let patch = try await worktree.diff(for: expected[0])
        XCTAssertEqual(patch, .patch("@@ -0,0 +1 @@\n+first"))

        // Untracked binary files and nested repositories get a note instead of a patch.
        try Data([0, 1, 2]).write(to: repo.appendingPathComponent("blob.bin"))
        try git(["init", "-q", "vendor/lib"])
        let listed = try await WorkspaceChanges.load(at: repo.path, scope: .worktree)
        XCTAssertEqual(listed.files.map(\.counted), [
            WorkspaceFile(path: "vendor/lib", added: 0, removed: 0, untracked: true),
            WorkspaceFile(path: "blob.bin", added: 0, removed: 0, untracked: true, binary: true),
            WorkspaceFile(path: "x.txt", added: 1, removed: 0, untracked: false),
        ])
        let nested = try await listed.diff(for: listed.files[0])
        let binary = try await listed.diff(for: listed.files[1])
        XCTAssertEqual(nested, .note("This folder is a separate Git repository."))
        XCTAssertEqual(binary, .note("Binary file not shown."))
        do {
            _ = try await WorkspaceChanges.load(at: repo.path, scope: .branch)
            XCTFail("A lone branch has nothing to compare with.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Choose a base branch to compare with main.")
        }
    }

    @MainActor
    func testModelFoldsFilesIndependentlyAndUnfoldsViewedFilesThatChange() async throws {
        try makeFeatureRepository()
        let model = ChangeBrowserModel(cwd: repo.path)
        model.reload()
        try await waitUntil { model.changes != nil }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.changes?.files.map(\.path), ["docs/b.txt", "a.txt", "c.txt"])
        XCTAssertEqual([model.headLabel, model.baseLabel], ["feature", "origin/main"])

        model.toggleFold("a.txt")
        model.toggleFold("c.txt")
        model.toggleFold("a.txt")
        XCTAssertEqual(model.folded, ["c.txt"])
        model.setAllFolded(true)
        XCTAssertEqual(model.folded, ["docs/b.txt", "a.txt", "c.txt"])
        model.setAllFolded(false)

        let docs = try XCTUnwrap(model.changes?.files.first)
        model.toggleViewed(docs)
        XCTAssertTrue(model.isViewed(docs))
        XCTAssertEqual(model.folded, ["docs/b.txt"])
        await model.loadDiff(docs)
        XCTAssertEqual(model.diffs["docs/b.txt"], .patch("@@ -1 +1,2 @@\n b\n+staged"))

        try "b\nstaged\nagain\n".write(to: repo.appendingPathComponent("docs/b.txt"), atomically: true, encoding: .utf8)
        let list = model.listID
        model.reload()
        try await waitUntil { model.listID > list }
        let changed = try XCTUnwrap(model.changes?.files.first)
        XCTAssertFalse(model.isViewed(changed))
        XCTAssertEqual(model.folded, [])
        XCTAssertEqual(model.diffs["docs/b.txt"], .patch("@@ -1 +1,2 @@\n b\n+staged"), "The old diff stays until the new one loads.")
        await model.loadDiff(changed)
        XCTAssertEqual(model.diffs["docs/b.txt"], .patch("@@ -1 +1,3 @@\n b\n+staged\n+again"))

        // A same-size edit keeps the line counts but still clears the review; untouched files stay reviewed.
        let edited = try XCTUnwrap(model.changes?.files.first { $0.path == "a.txt" })
        let untouched = try XCTUnwrap(model.changes?.files.first { $0.path == "c.txt" })
        model.toggleViewed(edited)
        model.toggleViewed(untouched)
        try "one\ntwo\nThree\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let previous = model.listID
        model.reload()
        try await waitUntil { model.listID > previous }
        let reloaded = try XCTUnwrap(model.changes?.files.first { $0.path == "a.txt" })
        XCTAssertEqual([reloaded.added, reloaded.removed], [edited.added, edited.removed])
        XCTAssertFalse(model.isViewed(reloaded))
        XCTAssertTrue(model.isViewed(try XCTUnwrap(model.changes?.files.first { $0.path == "c.txt" })))
        XCTAssertEqual(model.folded, ["c.txt"])

        model.select(head: "main")
        XCTAssertEqual(model.scope, .branch)
        XCTAssertNil(model.changes)
        try await waitUntil { model.changes != nil }
        XCTAssertEqual(model.changes?.files, [])
        XCTAssertEqual(model.emptyMessage, "No changes between origin/main and main.")
        model.select(scope: .unstaged)
        XCTAssertNil(model.head)
        try await waitUntil { model.changes != nil }
        XCTAssertEqual(model.changes?.files.map(\.path), ["docs/b.txt", "a.txt"])
        model.filter = "DOCS"
        XCTAssertEqual(model.visibleFiles.map(\.path), ["docs/b.txt"])
        model.filter = "missing"
        XCTAssertEqual(model.visibleFiles, [])
    }

    @MainActor
    func testChangesTabRendersEveryFileExpandedWithColoredDiffs() async throws {
        _ = NSApplication.shared
        try initRepository()
        func write(_ text: String, to path: String) throws {
            try (text + "\n").write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try write("Morning", to: "a.txt")
        try git(["add", "."])
        try git(["commit", "-qm", "Initial text"])
        try git(["checkout", "-qb", "feature"])
        try write("Sunrise", to: "a.txt")
        try write("Winter", to: "b.txt")
        try git(["add", "."])
        try git(["commit", "-qm", "Feature text"])
        try write("Sunset", to: "a.txt")
        try write("Spring", to: "b.txt")
        try git(["add", "b.txt"])
        try write("Meadow", to: "c.txt")

        let model = ChangeBrowserModel.shared(for: repo.path)
        // The text for each added and deleted line appears only when its own file is expanded.
        try await checkRenderedDiff(width: 760, name: "changes-browser-dark",
                                    expected: ["Sunrise", "Sunset", "Winter", "Spring", "Meadow"]) {
            model.diffs.count == 3
        }

        // The narrowest docked inspector should also show both committed files against main.
        model.select(scope: .branch)
        try await checkRenderedDiff(width: 330, name: "changes-browser-branch-narrow",
                                    expected: ["Morning", "Sunrise", "Winter"]) {
            model.changes?.files.count == 2 && model.diffs.count == 2
        }
    }

    @MainActor
    private func checkRenderedDiff(width: CGFloat, name: String, expected: [String], ready: () -> Bool) async throws {
        let content = ChangeBrowser(cwd: repo.path).environment(DesktopStore())
            .environment(\.colorScheme, .dark).popupHost()
        let host = NSHostingView(rootView: content)
        let window = ScaledWindow(contentRect: NSRect(x: -12_000, y: 0, width: width, height: 520),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.scale = 2
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await waitUntil(ready)
        var image: NSBitmapImageRep?
        var visible = ""
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            image = rep

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.revision = VNRecognizeTextRequestRevision2
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = true
            request.customWords = expected
            try VNImageRequestHandler(cgImage: try XCTUnwrap(rep.cgImage)).perform([request])
            visible = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        } while !expected.allSatisfy(visible.localizedCaseInsensitiveContains) && ContinuousClock.now < deadline

        let missing = expected.filter { !visible.localizedCaseInsensitiveContains($0) }
        XCTAssertTrue(missing.isEmpty, "Missing expanded diff lines \(missing). Visible text:\n\(visible)")
        let rep = try XCTUnwrap(image)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
    }

    // MARK: Fixtures

    /// `main` holds a.txt and is pushed to `origin`; `feature` adds one commit, then the working
    /// tree gets a staged edit, an unstaged edit, and an untracked file.
    private func makeFeatureRepository() throws {
        try initRepository()
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "A"])
        let remote = base.appendingPathComponent("origin.git")
        try git(["init", "-q", "--bare", remote.path])
        try git(["remote", "add", "origin", remote.path])
        try git(["push", "-q", "--set-upstream", "origin", "main"])
        try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        try git(["checkout", "-qb", "feature"])
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "one\ntwo\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "b\n".write(to: repo.appendingPathComponent("docs/b.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "B"])
        try "b\nstaged\n".write(to: repo.appendingPathComponent("docs/b.txt"), atomically: true, encoding: .utf8)
        try git(["add", "docs/b.txt"])
        try "one\ntwo\nthree\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "x\ny".write(to: repo.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
    }

    private func initRepository() throws {
        try git(["init", "-q", "-b", "main"])
    }

    private func git(_ arguments: [String], input: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                             "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let input { try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting for changes.") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private extension WorkspaceFile {
    /// The file without its content fingerprint, which differs between runs.
    var counted: WorkspaceFile {
        WorkspaceFile(path: path, added: added, removed: removed, untracked: untracked, binary: binary)
    }
}
