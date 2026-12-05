import AppKit
import Foundation
import SwiftUI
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
            try await WorkspaceChanges.load(refs: refs, scope: scope, head: head, base: base).files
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
        XCTAssertEqual(branch.files, committed)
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
        XCTAssertEqual(staged.files, expected)
        XCTAssertEqual(worktree.files, expected)
        XCTAssertEqual(worktree.branch, "main")
        let patch = try await worktree.diff(for: expected[0])
        XCTAssertEqual(patch, .patch("@@ -0,0 +1 @@\n+first"))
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
        try makeFeatureRepository()
        let content = ChangeBrowser(cwd: repo.path).environmentObject(DesktopStore())
            .environment(\.colorScheme, .dark).popupHost()
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: -12_000, y: 0, width: 760, height: 520),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let model = ChangeBrowserModel.shared(for: repo.path)
        try await waitUntil { model.diffs.count == 3 }
        var image: NSBitmapImageRep?
        var greenRows = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            image = rep
            // Split view: added lines fill the right column with a green tint.
            let x = rep.pixelsWide * 3 / 4
            greenRows = stride(from: 0, to: rep.pixelsHigh, by: 2).filter { y in
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return color.greenComponent - color.redComponent > 0.04
            }.count
        } while greenRows < 8 && ContinuousClock.now < deadline
        XCTAssertGreaterThanOrEqual(greenRows, 8, "All three files should show their added lines without clicking.")
        let png = try XCTUnwrap(XCTUnwrap(image).representation(using: .png, properties: [:]))
        add(XCTAttachment(data: png, uniformTypeIdentifier: "public.png"))
        if let folder = ProcessInfo.processInfo.environment["AZEL_UI_SNAPSHOTS"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("changes-browser-dark.png"))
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

    private func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                             "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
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
