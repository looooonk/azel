import Foundation
import XCTest
@testable import AzelMac

final class RepositoryActionTests: XCTestCase {
    func testMultiRootDeduplicationAndConfirmedActionsAgainstALocalRemote() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = base.appendingPathComponent("work")
        let nested = repo.appendingPathComponent("nested")
        let bare = base.appendingPathComponent("mirror.git")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func git(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repo.path] + args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, args.joined(separator: " "))
        }
        try git(["init", "--bare", bare.path])
        try git(["init", "-b", "main"])
        try git(["config", "user.name", "Azel test"])
        try git(["config", "user.email", "test@example.invalid"])
        try git(["config", "commit.gpgSign", "false"])
        try git(["config", "core.hooksPath", "/dev/null"])
        let file = repo.appendingPathComponent("notes.txt")
        try "before\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-m", "Initial change"])
        try git(["branch", "preview"])
        try git(["remote", "add", "origin", bare.path])
        try git(["push", "--set-upstream", "origin", "main"])
        // A tag can make "symbolic-ref --short HEAD" yield "heads/main".
        try git(["tag", "main", "HEAD"])
        try "after\n".write(to: file, atomically: true, encoding: .utf8)
        let records = await DesktopRepository.discover([repo.path, nested.path, base.path])
        XCTAssertEqual(records.count, 1)
        let change = try XCTUnwrap(records.first)
        XCTAssertEqual(change.changedFiles, 1)
        XCTAssertFalse(change.canPush)
        XCTAssertFalse(change.hasStaged)
        try await change.commit(message: "Update notes", includeAll: true)
        let current = await DesktopRepository.discover([repo.path])
        let committed = try XCTUnwrap(current.first)
        XCTAssertEqual(committed.changedFiles, 0)
        XCTAssertTrue(committed.canPush)
        try await committed.push()
        try await committed.switchTo("preview")
        let switched = await DesktopRepository.discover([repo.path])
        XCTAssertEqual(switched.first?.branch, "preview")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "before\n")
        do {
            try await committed.push()
            XCTFail("A stale dialog should not push from the newly selected branch.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("branch changed")) }
    }
}
