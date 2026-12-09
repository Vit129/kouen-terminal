import XCTest
@testable import KouenCore

final class StrayAgentWorktreeTests: XCTestCase {
    private var tempDir: String!
    private var repoPath: String!
    private let mgr = WorktreeManager()

    override func setUpWithError() throws {
        tempDir = NSTemporaryDirectory() + "kouen-stray-wt-\(UUID().uuidString.prefix(8))"
        repoPath = tempDir + "/repo"
        try FileManager.default.createDirectory(atPath: repoPath, withIntermediateDirectories: true)
        shell("git init", in: repoPath)
        shell("git branch -m main", in: repoPath)
        shell("git config user.name 'Test Runner'", in: repoPath)
        shell("git config user.email 'test@example.com'", in: repoPath)
        shell("echo base > base.txt && git add base.txt && git commit -m 'init'", in: repoPath)
    }

    override func tearDownWithError() throws {
        if let dir = tempDir { try? FileManager.default.removeItem(atPath: dir) }
    }

    func testDeleteBranchIfSafeDeletesAgentBranchWhenAheadZero() throws {
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-1", branch: "agent/ahead-zero", baseRef: "main"))
        XCTAssertTrue(mgr.remove(repoPath: repoPath, worktreePath: wtPath))

        XCTAssertTrue(mgr.deleteBranchIfSafe(repoPath: repoPath, branch: "agent/ahead-zero"))
        XCTAssertFalse(branchExists("agent/ahead-zero"))
    }

    func testDeleteBranchIfSafeDeletesAgentBranchWhenMerged() throws {
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-2", branch: "agent/merged", baseRef: "main"))
        shell("echo work > work.txt && git add work.txt && git commit -m 'agent work'", in: wtPath)
        XCTAssertTrue(mgr.remove(repoPath: repoPath, worktreePath: wtPath))
        XCTAssertTrue(mgr.merge(repoPath: repoPath, branch: "agent/merged", message: "merge agent/merged"))

        XCTAssertTrue(mgr.deleteBranchIfSafe(repoPath: repoPath, branch: "agent/merged"))
        XCTAssertFalse(branchExists("agent/merged"))
    }

    func testDeleteBranchIfSafeDeletesAgentBranchWhenSquashMerged() throws {
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-3", branch: "agent/squashed", baseRef: "main"))
        shell("echo squash > squash.txt && git add squash.txt && git commit -m 'squash work'", in: wtPath)
        XCTAssertTrue(mgr.remove(repoPath: repoPath, worktreePath: wtPath))
        shell("git merge --squash agent/squashed && git commit -m 'squash merge'", in: repoPath)

        XCTAssertTrue(mgr.deleteBranchIfSafe(repoPath: repoPath, branch: "agent/squashed"))
        XCTAssertFalse(branchExists("agent/squashed"))
    }

    func testDeleteBranchIfSafePreservesUnmergedAgentBranch() throws {
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-4", branch: "agent/unmerged", baseRef: "main"))
        shell("echo unmerged > unmerged.txt && git add unmerged.txt && git commit -m 'unmerged work'", in: wtPath)
        XCTAssertTrue(mgr.remove(repoPath: repoPath, worktreePath: wtPath))

        XCTAssertFalse(mgr.deleteBranchIfSafe(repoPath: repoPath, branch: "agent/unmerged"))
        XCTAssertTrue(branchExists("agent/unmerged"))
    }

    func testDeleteBranchIfSafeIgnoresNonAgentBranch() throws {
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "feat-1", branch: "feat/keep-me", baseRef: "main"))
        XCTAssertTrue(mgr.remove(repoPath: repoPath, worktreePath: wtPath))

        XCTAssertFalse(mgr.deleteBranchIfSafe(repoPath: repoPath, branch: "feat/keep-me"))
        XCTAssertTrue(branchExists("feat/keep-me"))
    }

    func testFindStrayAgentWorktreesFiltersActiveAndNonAgent() throws {
        let activePath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-active", branch: "agent/active", baseRef: "main"))
        let strayPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "agent-stray", branch: "agent/stray", baseRef: "main"))
        let activeAutoPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "auto-active", branch: "auto/active", baseRef: "main"))
        let strayAutoPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "auto-stray", branch: "auto/stray", baseRef: "main"))
        let strayAutoBranchPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "run-1", branch: "auto/branch-only", baseRef: "main"))
        let nonAgentPath = try XCTUnwrap(mgr.create(repoPath: repoPath, sessionID: "feature-1", branch: "feat/one", baseRef: "main"))

        let strays = mgr.findStrayAgentWorktrees(in: repoPath, activeWorktreePaths: [activePath, activeAutoPath])
        let strayPaths = Set(strays.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path })

        let expectedStray = URL(fileURLWithPath: strayPath).resolvingSymlinksInPath().path
        let expectedAuto = URL(fileURLWithPath: strayAutoPath).resolvingSymlinksInPath().path
        let expectedAutoBranch = URL(fileURLWithPath: strayAutoBranchPath).resolvingSymlinksInPath().path
        let resolvedActive = URL(fileURLWithPath: activePath).resolvingSymlinksInPath().path
        let resolvedActiveAuto = URL(fileURLWithPath: activeAutoPath).resolvingSymlinksInPath().path
        let resolvedNonAgent = URL(fileURLWithPath: nonAgentPath).resolvingSymlinksInPath().path

        XCTAssertEqual(strayPaths, [expectedStray, expectedAuto, expectedAutoBranch])
        XCTAssertFalse(strayPaths.contains(resolvedActive))
        XCTAssertFalse(strayPaths.contains(resolvedActiveAuto))
        XCTAssertFalse(strayPaths.contains(resolvedNonAgent))
    }

    private func branchExists(_ branch: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["rev-parse", "--verify", "refs/heads/\(branch)"]
        process.currentDirectoryURL = URL(fileURLWithPath: repoPath)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    @discardableResult
    private func shell(_ command: String, in dir: String) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
