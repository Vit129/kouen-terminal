import Foundation
import XCTest

/// Worktree isolation — CLI-only E2E ported from
/// `Tests/KouenRobotTests/suites/worktree_isolation_cli.robot`.
///
/// Runs against an isolated `KouenDaemon` on a temporary `KOUEN_HOME` + socket so it never
/// touches any live user daemon.
final class WorktreeIsolationCLITests: XCTestCase {
    private let workspace = "Default"
    private let gitURL = URL(fileURLWithPath: "/usr/bin/git")

    private var helper: IsolatedDaemonTestHelper!
    private var repoDir: URL!

    override func setUpWithError() throws {
        helper = try IsolatedDaemonTestHelper(prefix: "kwt")
        try helper.start()

        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        repoDir = URL(fileURLWithPath: "/tmp/kwt-repo-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        XCTAssertEqual(try runGit(["init"]).exitCode, 0)
        _ = try runGit(["config", "user.name", "Kouen Test"])
        _ = try runGit(["config", "user.email", "kouen-test@example.com"])
        let commit = try runGit(["commit", "--allow-empty", "-m", "init"])
        XCTAssertEqual(commit.exitCode, 0, commit.stderr)
    }

    override func tearDownWithError() throws {
        helper?.stop()
        helper = nil
        if let repoDir {
            try? FileManager.default.removeItem(at: repoDir)
            self.repoDir = nil
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func runCLI(_ args: [String]) throws -> IsolatedDaemonTestHelper.CommandResult {
        try helper.runCLI(args)
    }

    @discardableResult
    private func runGit(_ args: [String], in directory: URL? = nil) throws -> IsolatedDaemonTestHelper.CommandResult {
        try IsolatedDaemonTestHelper.runProcess(
            gitURL,
            arguments: args,
            currentDirectoryURL: directory ?? repoDir
        )
    }

    private func createIsolatedSession(branch: String) throws -> String {
        let result = try runCLI([
            "new-session",
            "--workspace", workspace,
            "--isolate",
            "--branch", branch,
            "--repo", repoDir.path,
        ])
        XCTAssertEqual(result.exitCode, 0, "Failed to create isolated session: \(result.stderr)")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func selectSession(_ sessionID: String) throws {
        let result = try runCLI([
            "select-session",
            "--workspace", workspace,
            "--session", sessionID,
        ])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
    }

    private func getTabID(forSession sessionID: String) throws -> String {
        let result = try runCLI([
            "list-windows",
            "--session", sessionID,
            "-F", "#{window_id}",
        ])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let firstLine = result.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .first ?? ""
        return firstLine.replacingOccurrences(of: "@", with: "")
    }

    private func getActivePane(tabID: String) throws -> String {
        let result = try runCLI(["list-panes", "--tab", tabID])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let lines = result.stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
        guard let activeLine = lines.first(where: { $0.contains("(active)") }) else {
            XCTFail("No active pane found in list-panes output: \(result.stdout)")
            return ""
        }
        // Format: "1: pane <UUID> surface <UUID> (active)"
        let parts = activeLine.components(separatedBy: "pane ")
        guard parts.count >= 2 else {
            XCTFail("Unexpected list-panes line format: \(activeLine)")
            return ""
        }
        return parts[1].components(separatedBy: " ").first ?? ""
    }

    private func gitWorktreeList() throws -> String {
        let result = try runGit(["worktree", "list"])
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        return result.stdout
    }

    private func assertGitWorktreeContains(branch: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let list = try gitWorktreeList()
        XCTAssertTrue(list.contains(branch), "Expected git worktree list to contain '\(branch)', got:\n\(list)", file: file, line: line)
    }

    private func assertGitWorktreeDoesNotContainAfterClose(
        branch: String,
        timeout: TimeInterval = 5.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastList = ""
        while Date() < deadline {
            lastList = try gitWorktreeList()
            if !lastList.contains(branch) {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("Expected git worktree list NOT to contain '\(branch)', got:\n\(lastList)", file: file, line: line)
    }

    private func worktreeSubdirectories() throws -> [URL] {
        let base = repoDir.appendingPathComponent(".kouen-worktrees", isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return contents.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    // MARK: - 1-4: Worktree Lifecycle

    func test_01_createIsolatedSessionViaCLI() throws {
        let sid = try createIsolatedSession(branch: "feat-create")
        try assertGitWorktreeContains(branch: "feat-create")

        let has = try runCLI(["has-session", "--session", sid])
        XCTAssertEqual(has.exitCode, 0, has.stderr)
    }

    func test_02_twoIsolatedSessionsGetIndependentBranches() throws {
        let s1 = try createIsolatedSession(branch: "branch-alpha")
        let s2 = try createIsolatedSession(branch: "branch-beta")
        try assertGitWorktreeContains(branch: "branch-alpha")
        try assertGitWorktreeContains(branch: "branch-beta")
        XCTAssertNotEqual(s1, s2)
    }

    func test_03_closeIsolatedSessionRemovesCleanWorktree() throws {
        let sid = try createIsolatedSession(branch: "to-delete")
        try assertGitWorktreeContains(branch: "to-delete")

        let close = try runCLI(["close-session", "--session", sid])
        XCTAssertEqual(close.exitCode, 0, close.stderr)
        try assertGitWorktreeDoesNotContainAfterClose(branch: "to-delete")
    }

    func test_04_closeIsolatedSessionKeepsDirtyWorktree() throws {
        let sid = try createIsolatedSession(branch: "dirty-keep")
        let dirs = try worktreeSubdirectories()
        XCTAssertFalse(dirs.isEmpty, "Expected a worktree directory under .kouen-worktrees")

        let dirtyFile = dirs[0].appendingPathComponent("uncommitted.txt")
        try "dirty content".write(to: dirtyFile, atomically: true, encoding: .utf8)

        let close = try runCLI(["close-session", "--session", sid])
        XCTAssertEqual(close.exitCode, 0, close.stderr)
        Thread.sleep(forTimeInterval: 1.0)
        try assertGitWorktreeContains(branch: "dirty-keep")
    }

    // MARK: - 5: Git Checkout Isolation

    func test_05_gitCheckoutInMainRepoDoesNotAffectIsolatedSession() throws {
        _ = try createIsolatedSession(branch: "stable-iso")

        XCTAssertEqual(try runGit(["branch", "other-main"]).exitCode, 0)
        XCTAssertEqual(try runGit(["checkout", "other-main"]).exitCode, 0)

        let mainBranch = try runGit(["branch", "--show-current"])
        XCTAssertEqual(mainBranch.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "other-main")

        let dirs = try worktreeSubdirectories()
        XCTAssertFalse(dirs.isEmpty, "Expected a worktree directory under .kouen-worktrees")
        let wtBranch = try runGit(["branch", "--show-current"], in: dirs[0])
        XCTAssertEqual(wtBranch.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "stable-iso")

        XCTAssertEqual(try runGit(["checkout", "-"]).exitCode, 0)
    }

    // MARK: - 6-7: Session Focus Memory

    func test_06_sessionFocusRememberedAfterSwitch() throws {
        _ = try createIsolatedSession(branch: "focus-a")
        let s2 = try createIsolatedSession(branch: "focus-b")
        let s3 = try createIsolatedSession(branch: "focus-c")

        try selectSession(s2)
        try selectSession(s3)
        try selectSession(s2)

        let has = try runCLI(["has-session", "--session", s2])
        XCTAssertEqual(has.exitCode, 0, has.stderr)
    }

    func test_07_workspaceRemembersActiveSessionPerTab() throws {
        let s1 = try createIsolatedSession(branch: "ws-a1")
        let s2 = try createIsolatedSession(branch: "ws-a2")
        let s3 = try createIsolatedSession(branch: "ws-a3")

        try selectSession(s2)
        try selectSession(s3)
        try selectSession(s2)

        XCTAssertEqual(try runCLI(["has-session", "--session", s2]).exitCode, 0)
        XCTAssertEqual(try runCLI(["has-session", "--session", s1]).exitCode, 0)
        XCTAssertEqual(try runCLI(["has-session", "--session", s3]).exitCode, 0)
    }

    // MARK: - 8-9: Pane Operations

    func test_08_splitInIsolatedSessionCreatesSecondSurface() throws {
        let sid = try createIsolatedSession(branch: "split-cli")
        let tabID = try getTabID(forSession: sid)

        let split = try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"])
        XCTAssertEqual(split.exitCode, 0, "Split failed: \(split.stderr)")

        let panes = try runCLI(["list-panes", "--tab", tabID])
        XCTAssertEqual(panes.exitCode, 0, panes.stderr)
        let paneCount = panes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).count
        XCTAssertGreaterThanOrEqual(paneCount, 2)
    }

    func test_09_closeSessionWithSplitPanesRemovesWorktree() throws {
        let sid = try createIsolatedSession(branch: "split-close")
        let tabID = try getTabID(forSession: sid)

        let split = try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"])
        XCTAssertEqual(split.exitCode, 0, split.stderr)

        let close = try runCLI(["close-session", "--session", sid])
        XCTAssertEqual(close.exitCode, 0, close.stderr)
        try assertGitWorktreeDoesNotContainAfterClose(branch: "split-close")
    }

    // MARK: - 10: Detached HEAD

    func test_10_isolateWithoutBranchCreatesDetachedHEAD() throws {
        let result = try runCLI([
            "new-session",
            "--workspace", workspace,
            "--isolate",
            "--repo", repoDir.path,
        ])
        XCTAssertEqual(result.exitCode, 0, result.stderr)

        let list = try gitWorktreeList()
        XCTAssertTrue(list.contains("detached"), "Expected detached HEAD in git worktree list, got:\n\(list)")
    }

    // MARK: - 11: Multiple Close Independence

    func test_11_closeOneIsolatedDoesNotAffectAnother() throws {
        let s1 = try createIsolatedSession(branch: "indep-x")
        let s2 = try createIsolatedSession(branch: "indep-y")

        let close = try runCLI(["close-session", "--session", s1])
        XCTAssertEqual(close.exitCode, 0, close.stderr)

        try assertGitWorktreeDoesNotContainAfterClose(branch: "indep-x")
        try assertGitWorktreeContains(branch: "indep-y")

        let has = try runCLI(["has-session", "--session", s2])
        XCTAssertEqual(has.exitCode, 0, has.stderr)
    }

    // MARK: - 12-15: Split + Switch Session Stress

    func test_12_splitRightThenSwitchSessions() throws {
        let s1 = try createIsolatedSession(branch: "split-r-sw")
        let tabID = try getTabID(forSession: s1)

        let split = try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"])
        XCTAssertEqual(split.exitCode, 0, "Split right failed: \(split.stderr)")

        let s2 = try createIsolatedSession(branch: "split-r-other")
        try selectSession(s2)
        try selectSession(s1)

        let panes = try runCLI(["list-panes", "--tab", tabID])
        XCTAssertEqual(panes.exitCode, 0, panes.stderr)
        let paneCount = panes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).count
        XCTAssertGreaterThanOrEqual(paneCount, 2)
        try assertGitWorktreeContains(branch: "split-r-sw")
    }

    func test_13_splitDownThenSwitchSessions() throws {
        let s1 = try createIsolatedSession(branch: "split-d-sw")
        let tabID = try getTabID(forSession: s1)

        let split = try runCLI(["new-split", "--tab", tabID, "--direction", "vertical"])
        XCTAssertEqual(split.exitCode, 0, "Split down failed: \(split.stderr)")

        let s2 = try createIsolatedSession(branch: "split-d-other")
        try selectSession(s2)
        try selectSession(s1)

        let panes = try runCLI(["list-panes", "--tab", tabID])
        XCTAssertEqual(panes.exitCode, 0, panes.stderr)
        let paneCount = panes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).count
        XCTAssertGreaterThanOrEqual(paneCount, 2)
        try assertGitWorktreeContains(branch: "split-d-sw")
    }

    func test_14_splitBothDirectionsThenSwitchMultipleTimes() throws {
        let s1 = try createIsolatedSession(branch: "split-both")
        let tabID = try getTabID(forSession: s1)

        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"]).exitCode, 0)
        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "vertical"]).exitCode, 0)

        let s2 = try createIsolatedSession(branch: "split-both-b")
        let s3 = try createIsolatedSession(branch: "split-both-c")
        try selectSession(s2)
        try selectSession(s3)
        try selectSession(s1)

        let panesAfter = try runCLI(["list-panes", "--tab", tabID])
        XCTAssertEqual(panesAfter.exitCode, 0, panesAfter.stderr)
        let paneCount = panesAfter.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).count
        XCTAssertGreaterThanOrEqual(paneCount, 3)
        try assertGitWorktreeContains(branch: "split-both")
    }

    func test_15_rapidSessionSwitchingPreservesAllWorktrees() throws {
        let s1 = try createIsolatedSession(branch: "rapid-a")
        let s2 = try createIsolatedSession(branch: "rapid-b")
        let s3 = try createIsolatedSession(branch: "rapid-c")

        try selectSession(s1)
        try selectSession(s2)
        try selectSession(s3)
        try selectSession(s1)
        try selectSession(s3)
        try selectSession(s2)
        try selectSession(s1)

        try assertGitWorktreeContains(branch: "rapid-a")
        try assertGitWorktreeContains(branch: "rapid-b")
        try assertGitWorktreeContains(branch: "rapid-c")

        XCTAssertEqual(try runCLI(["has-session", "--session", s1]).exitCode, 0)
        XCTAssertEqual(try runCLI(["has-session", "--session", s2]).exitCode, 0)
        XCTAssertEqual(try runCLI(["has-session", "--session", s3]).exitCode, 0)
    }

    // MARK: - 16-18: Pane Focus Preservation

    func test_16_splitRightFocusPreservedAfterSwitch() throws {
        let s1 = try createIsolatedSession(branch: "focus-r")
        let tabID = try getTabID(forSession: s1)

        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"]).exitCode, 0)
        let before = try getActivePane(tabID: tabID)

        let s2 = try createIsolatedSession(branch: "focus-r-other")
        try selectSession(s2)
        try selectSession(s1)

        let after = try getActivePane(tabID: tabID)
        XCTAssertEqual(before, after, "Active pane changed after switch!")
    }

    func test_17_splitDownFocusPreservedAfterSwitch() throws {
        let s1 = try createIsolatedSession(branch: "focus-d")
        let tabID = try getTabID(forSession: s1)

        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "vertical"]).exitCode, 0)
        let before = try getActivePane(tabID: tabID)

        let s2 = try createIsolatedSession(branch: "focus-d-other")
        try selectSession(s2)
        try selectSession(s1)

        let after = try getActivePane(tabID: tabID)
        XCTAssertEqual(before, after, "Active pane changed after switch!")
    }

    func test_18_splitBothThenSwitchFocusStaysOnLastActivePane() throws {
        let s1 = try createIsolatedSession(branch: "focus-both")
        let tabID = try getTabID(forSession: s1)

        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "horizontal"]).exitCode, 0)
        XCTAssertEqual(try runCLI(["new-split", "--tab", tabID, "--direction", "vertical"]).exitCode, 0)
        let before = try getActivePane(tabID: tabID)

        let s2 = try createIsolatedSession(branch: "focus-both-b")
        let s3 = try createIsolatedSession(branch: "focus-both-c")
        try selectSession(s2)
        try selectSession(s3)
        try selectSession(s1)

        let after = try getActivePane(tabID: tabID)
        XCTAssertEqual(before, after, "Active pane changed after multi-switch!")
    }
}
