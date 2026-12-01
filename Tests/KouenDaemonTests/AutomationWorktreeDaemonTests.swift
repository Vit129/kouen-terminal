import Foundation
import XCTest
@testable import KouenCore
@testable import KouenDaemonCore
@testable import KouenIPC

final class AutomationWorktreeDaemonTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-wt-daemon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    private func initGitRepo() throws -> URL {
        let repo = root.appendingPathComponent("repo-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        XCTAssertEqual(runGit(["init", "-b", "main"], in: repo).status, 0)
        XCTAssertEqual(
            runGit(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "--allow-empty", "-m", "init"], in: repo).status,
            0
        )
        return repo
    }

    private func runGit(_ args: [String], in dir: URL) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = dir
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (p.terminationStatus, str)
    }

    func testWorktreeRunNowCreatesWorktreeAndSetsTabMetadata() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "wt run", intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        let exp = expectation(description: "off-lock runNow")
        final class ReplyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: IPCResponse?
            var value: IPCResponse? {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); defer { lock.unlock() }; _value = newValue }
            }
        }
        let replyBox = ReplyBox()
        let handled = registry.handleOffLock(.automationRunNow(id: created.id)) { resp in
            replyBox.value = resp
            exp.fulfill()
        }
        XCTAssertTrue(handled)
        wait(for: [exp], timeout: 15.0)
        let reply = replyBox.value
        guard case .ok = reply else {
            return XCTFail("Expected .ok, got \(String(describing: reply))")
        }

        let wtBase = repo.appendingPathComponent(".kouen-worktrees")
        let entries = try FileManager.default.contentsOfDirectory(atPath: wtBase.path)
        let wtFolder = try XCTUnwrap(entries.first(where: { $0.hasPrefix("auto-") }))
        let wtURL = wtBase.appendingPathComponent(wtFolder)
        let branchCheck = runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: wtURL)
        XCTAssertTrue(branchCheck.output.hasPrefix("auto/"))

        if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)) {
            XCTAssertEqual(info.lastRunStatus, "ok")
        } else {
            XCTFail("Expected automationGet")
        }

        guard case let .snapshot(snap) = registry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot")
        }
        let allTabs = snap.workspaces.flatMap(\.sessions).flatMap(\.tabs)
        let matchingTab = allTabs.first(where: { $0.worktreePath != nil })
        XCTAssertNotNil(matchingTab)
        let resolvedWtPath = URL(fileURLWithPath: wtURL.path).resolvingSymlinksInPath().path
        let resolvedTabWt = matchingTab?.worktreePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let resolvedTabCwd = matchingTab.map { URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path }
        XCTAssertEqual(resolvedTabWt, resolvedWtPath)
        XCTAssertEqual(resolvedTabCwd, resolvedWtPath)
    }

    func testBadBaseBranchRecordsWorktreeCreateFailedAndAddsNoSession() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "bad branch", intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "nope")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        let beforeSessions: Int
        if case let .snapshot(s) = registry.handle(.getSnapshot) {
            beforeSessions = s.workspaces.flatMap(\.sessions).count
        } else {
            return XCTFail("Expected .snapshot")
        }

        let exp = expectation(description: "off-lock fail")
        final class FailBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: IPCResponse?
            var value: IPCResponse? {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); defer { lock.unlock() }; _value = newValue }
            }
        }
        let replyBox = FailBox()
        XCTAssertTrue(registry.handleOffLock(.automationRunNow(id: created.id)) { resp in
            replyBox.value = resp
            exp.fulfill()
        })
        wait(for: [exp], timeout: 15.0)
        let reply = replyBox.value
        if case .error = reply {
            // expected
        } else {
            XCTFail("Expected .error, got \(String(describing: reply))")
        }

        if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)) {
            XCTAssertEqual(info.lastRunStatus, "error: worktree create failed")
        }
        if case let .snapshot(s) = registry.handle(.getSnapshot) {
            XCTAssertEqual(s.workspaces.flatMap(\.sessions).count, beforeSessions)
        }
    }

    func testValidationRejectsNonGitAndBadModeAndBadBranch() throws {
        let nonGit = root.appendingPathComponent("nongit", isDirectory: true)
        try FileManager.default.createDirectory(at: nonGit, withIntermediateDirectories: true)
        let registry = SurfaceRegistry()

        guard case .error = registry.handle(.automationCreate(
            repoPath: nonGit.path, workspaceID: nil, agent: "claude", prompt: "x", intervalMinutes: 0,
            options: AutomationOptions(workspaceMode: "worktree")
        )) else {
            return XCTFail("Expected .error for non-git worktree")
        }

        let repo = try initGitRepo()
        guard case .error = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "x", intervalMinutes: 0,
            options: AutomationOptions(workspaceMode: "weird")
        )) else {
            return XCTFail("Expected .error for weird mode")
        }

        guard case .error = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "x", intervalMinutes: 0,
            options: AutomationOptions(baseBranch: "-x")
        )) else {
            return XCTFail("Expected .error for -x branch")
        }
    }

    func testSchedulerFailingPrecheckDoesNotCreateWorktree() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "skip wt", intervalMinutes: 1,
            options: AutomationOptions(precheckCommand: "exit 1", workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        registry.tickAutomations()
        let deadline = Date().addingTimeInterval(5.0)
        var status: String?
        while Date() < deadline {
            if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)),
               let s = info.lastRunStatus, s.hasPrefix("skipped") {
                status = s
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(status, "skipped: precheck exit 1")
        let wtBase = repo.appendingPathComponent(".kouen-worktrees")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtBase.path))
    }

    func testCurrentFolderRunsSynchronouslyWithoutWorktree() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "cur", intervalMinutes: 0
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        XCTAssertFalse(registry.handleOffLock(.automationRunNow(id: created.id)) { _ in })
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected .ok synchronously")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".kouen-worktrees").path))
    }
}
