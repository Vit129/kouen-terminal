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

    func testWorktreeRunNowRunsADisabledAutomationLikeTheNonWorktreePath() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()
        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "wt disabled", intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        _ = registry.handle(.automationSetEnabled(id: created.id, enabled: false))

        let exp = expectation(description: "off-lock runNow on disabled automation")
        final class ReplyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: IPCResponse?
            var value: IPCResponse? {
                get { lock.lock(); defer { lock.unlock() }; return _value }
                set { lock.lock(); defer { lock.unlock() }; _value = newValue }
            }
        }
        let replyBox = ReplyBox()
        XCTAssertTrue(registry.handleOffLock(.automationRunNow(id: created.id)) { resp in
            replyBox.value = resp
            exp.fulfill()
        })
        wait(for: [exp], timeout: 15.0)
        guard case .ok = replyBox.value else {
            return XCTFail("Run Now must not abort a disabled automation, got \(String(describing: replyBox.value))")
        }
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

    func testBlockedAutomationPromptRecordsRealErrorInLastRunStatus() throws {
        let repo = try initGitRepo()
        try Data("dirty\n".utf8).write(to: repo.appendingPathComponent("dirty.txt"))
        let registry = SurfaceRegistry(automationPromptDelay: 0.01)

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "blocked prompt", intervalMinutes: 0
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        // Wait until the tab's gitBranch ("main") is populated or checkWriteOriginLocked blocks on protected branch
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected .ok")
        }

        // Wait for hookQueue prompt dispatch to run and record the real error
        let exp = expectation(description: "error recorded")
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)),
                   let status = info.lastRunStatus, status.hasPrefix("error: locked:") {
                    exp.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        wait(for: [exp], timeout: 6.0)
    }

    func testAutomationPromptWaitsForPaneReadinessBeforeTimeout() throws {
        let repo = try initGitRepo()
        try Data("dirty\n".utf8).write(to: repo.appendingPathComponent("dirty.txt"))
        let registry = SurfaceRegistry(automationPromptDelay: 5.0)

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "ready prompt", intervalMinutes: 0
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected .ok")
        }

        guard case let .snapshot(snap) = registry.handle(.getSnapshot),
              let surfaceID = snap.workspaces.first?.sessions.last?.tabs.first?.rootPane.allSurfaceIDs().first?.uuidString
        else {
            return XCTFail("Expected spawned automation surface")
        }

        // Simulate agent output arriving and going idle well before the 5s timeout.
        registry.noteSurfaceOutput(surfaceKey: surfaceID, data: Data("Claude Code > ".utf8))

        let exp = expectation(description: "prompt sent on readiness before 5s timeout")
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)),
                   let status = info.lastRunStatus, status.hasPrefix("error: locked:") {
                    exp.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        wait(for: [exp], timeout: 2.0)
    }

    func testAutomationOverlapGuardSkipsSecondTriggerWhileActive() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry(automationPromptDelay: 0.01)

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "overlap", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected first run to succeed")
        }

        let second = registry.handle(.automationRunNow(id: created.id))
        guard case let .error(msg) = second else {
            return XCTFail("Expected second run to be rejected, got \(second)")
        }
        XCTAssertTrue(msg.contains("already running"))

        if case let .automationInfo(info?) = registry.handle(.automationGet(id: created.id)) {
            XCTAssertEqual(info.lastRunStatus, "skipped: previous run active")
        } else {
            XCTFail("Expected automationGet")
        }
    }

    private func automationSurfaceIDs(in registry: SurfaceRegistry) -> Set<String> {
        guard case let .snapshot(snap) = registry.handle(.getSnapshot) else { return [] }
        var ids = Set<String>()
        for ws in snap.workspaces {
            for session in ws.sessions where session.name == "Automation" {
                if let leaf = session.tabs.first?.rootPane.allLeaves().first {
                    ids.insert((leaf.activeSurfaceID ?? leaf.surfaceID).uuidString)
                }
            }
        }
        return ids
    }

    private func automationSurfaceID(in registry: SurfaceRegistry, excluding: Set<String> = []) -> String? {
        automationSurfaceIDs(in: registry).subtracting(excluding).first
    }

    private func agentSnapshot(activity: AgentActivity) -> AgentSnapshot {
        AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 1234, activity: activity)
    }

    private func waitForPromptDelivered(in registry: SurfaceRegistry, id: UUID, timeout: TimeInterval = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if registry.isAutomationPromptDelivered(id) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return registry.isAutomationPromptDelivered(id)
    }

    func testAutomationOverlapReleasesOnErroredAndExitAfterDetectionButHoldsBeforePromptOrDetection() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry(automationPromptDelay: 0.25)

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "lifecycle", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        // Start run 1.
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected first run to succeed")
        }
        let surfaceID = try XCTUnwrap(automationSurfaceID(in: registry))

        // Before prompt is delivered: even if the pane reports .idle, lock must stay held.
        registry.applyAgentChanges([surfaceID: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .idle), subagents: [])])
        if case .error = registry.handle(.automationRunNow(id: created.id)) {
            // expected
        } else {
            XCTFail("Lock must not release before prompt is delivered")
        }

        // Separate registry with short prompt delay for post-delivery lifecycle checks.
        let registry2 = SurfaceRegistry(automationPromptDelay: 0.01)
        guard case let .automationInfo(auto2?) = registry2.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "err2", intervalMinutes: 1
        )) else { return XCTFail() }
        let existingBeforeRun2 = automationSurfaceIDs(in: registry2)
        guard case .ok = registry2.handle(.automationRunNow(id: auto2.id)) else { return XCTFail() }
        let surface2 = try XCTUnwrap(automationSurfaceID(in: registry2, excluding: existingBeforeRun2))
        XCTAssertTrue(waitForPromptDelivered(in: registry2, id: auto2.id), "prompt should be delivered before post-delivery checks")

        // After prompt delivered, BEFORE agent is detected (activity == nil, sawAgent == false): must stay held.
        if case .error = registry2.handle(.automationRunNow(id: auto2.id)) {
            // expected
        } else {
            XCTFail("Lock must stay held before agent is detected")
        }

        // Agent detected as working -> still held.
        registry2.applyAgentChanges([surface2: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .working), subagents: [])])
        if case .error = registry2.handle(.automationRunNow(id: auto2.id)) {
            // expected
        } else {
            XCTFail("Lock must stay held while agent is working")
        }

        // Agent exits while pane stays open (activity == nil, sawAgent == true) -> must release.
        registry2.applyAgentChanges([surface2: AgentDetector.AgentDetection(primary: nil, subagents: [])])
        let afterExit = registry2.handle(.automationRunNow(id: auto2.id))
        guard case .ok = afterExit else {
            return XCTFail("Lock must release when detected agent exits with pane open, got \(afterExit)")
        }

        // New run ends in .errored -> must release.
        let surface3 = try XCTUnwrap(automationSurfaceID(in: registry2, excluding: existingBeforeRun2.union([surface2])))
        XCTAssertTrue(waitForPromptDelivered(in: registry2, id: auto2.id), "prompt should be delivered for run 3")
        registry2.applyAgentChanges([surface3: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .errored), subagents: [])])
        let afterError = registry2.handle(.automationRunNow(id: auto2.id))
        guard case .ok = afterError else {
            return XCTFail("Lock must release when agent ends errored, got \(afterError)")
        }
    }

    func testAutomationOverlapLockIsPerPaneNotTabLevel() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry(automationPromptDelay: 0.01)

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "per-pane", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else { return XCTFail() }
        let autoSurfaceID = try XCTUnwrap(automationSurfaceID(in: registry))
        guard let autoUUID = SurfaceID(uuidString: autoSurfaceID),
              case let .snapshot(initialSnap) = registry.handle(.getSnapshot),
              let initialSession = initialSnap.workspaces.flatMap(\.sessions).first(where: { $0.name == "Automation" }),
              let initialTab = initialSession.tabs.first else {
            return XCTFail("Expected automation tab")
        }

        // Split a sibling pane in the same tab.
        guard case .paneID = registry.handle(.newSplit(tabID: initialTab.id, paneID: initialTab.rootPane.allLeaves().first?.id, direction: .horizontal, cwd: repo.path)) else {
            return XCTFail("Expected newSplit to succeed")
        }
        _ = autoUUID
        guard case let .snapshot(snap) = registry.handle(.getSnapshot),
              let session = snap.workspaces.flatMap(\.sessions).first(where: { $0.name == "Automation" }),
              let allSurfaces = session.tabs.first?.rootPane.allSurfaceIDs().map(\.uuidString),
              let siblingSurfaceID = allSurfaces.first(where: { $0 != autoSurfaceID }) else {
            return XCTFail("Expected sibling surface")
        }
        XCTAssertTrue(waitForPromptDelivered(in: registry, id: created.id), "prompt should be delivered before per-pane check")

        // Automation pane is working; sibling pane reports idle -> MUST NOT release lock!
        registry.applyAgentChanges([
            autoSurfaceID: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .working), subagents: []),
            siblingSurfaceID: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .idle), subagents: []),
        ])
        if case .error = registry.handle(.automationRunNow(id: created.id)) {
            // expected
        } else {
            XCTFail("Sibling pane reporting idle must not release automation overlap lock")
        }

        // Automation pane finishes (errored); sibling pane is still working -> MUST release lock!
        registry.applyAgentChanges([
            autoSurfaceID: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .errored), subagents: []),
            siblingSurfaceID: AgentDetector.AgentDetection(primary: agentSnapshot(activity: .working), subagents: []),
        ])
        let resp = registry.handle(.automationRunNow(id: created.id))
        guard case .ok = resp else {
            return XCTFail("Sibling pane working must not hold automation overlap lock, got \(resp)")
        }
    }

    func testMidFlightAbortCleansUpPreparedWorktree() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()
        let missingWorkspaceID = UUID()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: missingWorkspaceID, agent: "claude", prompt: "abort wt", intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        let exp = expectation(description: "off-lock abort cleanup")
        let handled = registry.handleOffLock(.automationRunNow(id: created.id)) { _ in
            exp.fulfill()
        }
        XCTAssertTrue(handled)
        wait(for: [exp], timeout: 15.0)

        let wtBase = repo.appendingPathComponent(".kouen-worktrees")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: wtBase.path)) ?? []
        XCTAssertTrue(remaining.filter { $0.hasPrefix("auto-") }.isEmpty, "aborted run must clean up its worktree: \(remaining)")
    }

    func testSweepStrayWorktreesIncludesAutoWorktreesAndAutoBranches() throws {
        let repo = try initGitRepo()
        let mgr = WorktreeManager()
        let wtPath = try XCTUnwrap(mgr.create(repoPath: repo.path, sessionID: "auto-stray-1", branch: "auto/stray-test", baseRef: "main"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtPath))

        SurfaceRegistry.sweepStrayAgentWorktrees(repoPaths: [repo.path], activeWorktreePaths: [])

        XCTAssertFalse(FileManager.default.fileExists(atPath: wtPath))
        XCTAssertNotEqual(runGit(["rev-parse", "--verify", "refs/heads/auto/stray-test"], in: repo).status, 0)
    }

    func testIsDirtyCachedRunsGitCheckOutsideRegistryLock() throws {
        let repo = try initGitRepo()
        XCTAssertEqual(runGit(["checkout", "-b", "feature/work"], in: repo).status, 0)
        final class ProbeState: @unchecked Sendable {
            private let lock = NSLock()
            var registry: SurfaceRegistry?
            var lockWasFreeDuringGitCheck = false
            var callCount = 0
        }
        let probe = ProbeState()
        let registry = SurfaceRegistry(computeDirtyTree: { _ in
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                // Acquiring .ping takes SurfaceRegistry.lock; succeeds only if lock is NOT held.
                _ = probe.registry?.handle(.ping)
                sem.signal()
            }
            let free = sem.wait(timeout: .now() + 2.0) == .success
            probe.lockWasFreeDuringGitCheck = free
            probe.callCount += 1
            return true
        })
        probe.registry = registry

        guard case let .snapshot(initialSnap) = registry.handle(.getSnapshot),
              let workspaceID = initialSnap.workspaces.first?.id,
              case let .sessionID(sessionID) = registry.handle(.newSession(workspaceID: workspaceID, cwd: repo.path, name: "dirty-test", shell: nil)),
              case let .snapshot(afterSnap) = registry.handle(.getSnapshot),
              let session = afterSnap.workspaces.flatMap(\.sessions).first(where: { $0.id == sessionID }),
              let leaf = session.tabs.first?.rootPane.allLeaves().first else {
            return XCTFail("Expected session surface")
        }
        let surfaceID = (leaf.activeSurfaceID ?? leaf.surfaceID).uuidString

        let response = registry.handle(.send(surfaceID: surfaceID, text: "echo hi\n", origin: .automation))
        XCTAssertEqual(probe.callCount, 1)
        XCTAssertTrue(probe.lockWasFreeDuringGitCheck, "git dirty check must run outside SurfaceRegistry.lock")
        guard case let .error(msg) = response else {
            return XCTFail("Expected dirty-tree rejection, got \(response)")
        }
        XCTAssertTrue(msg.contains("uncommitted changes"))
    }

    func testRunOffLockThenFireSkipsSpawnWhenShuttingDownAfterPrecheck() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()
        guard case let .snapshot(beforeSnap) = registry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot")
        }
        let beforeSessions = beforeSnap.workspaces.flatMap(\.sessions).count
        let startedFile = root.appendingPathComponent("precheck-started")
        let gateFile = root.appendingPathComponent("precheck-gate")
        let cmd = "touch '\(startedFile.path)'; while [ ! -f '\(gateFile.path)' ]; do sleep 0.02; done"

        guard case .automationInfo(.some) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "shutdown race", intervalMinutes: 1,
            options: AutomationOptions(precheckCommand: cmd, workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        registry.tickAutomations()

        let startDeadline = Date().addingTimeInterval(5.0)
        while Date() < startDeadline && !FileManager.default.fileExists(atPath: startedFile.path) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: startedFile.path), "precheck should have started")

        // Simulate DaemonServer.stop(): sets isShuttingDown = true and times out while precheck is in flight.
        registry.stopPrechecks(timeout: .milliseconds(50))

        // Unblock precheck so runOffLockThenFire proceeds past PrecheckRunner.run + prepareAutomationWorktree.
        FileManager.default.createFile(atPath: gateFile.path, contents: Data())
        registry.stopPrechecks(timeout: .seconds(5))

        guard case let .snapshot(snap) = registry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot")
        }
        let sessions = snap.workspaces.flatMap(\.sessions)
        XCTAssertEqual(sessions.count, beforeSessions, "No automation session should spawn after isShuttingDown")

        let wtBase = repo.appendingPathComponent(".kouen-worktrees")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: wtBase.path)) ?? []
        XCTAssertTrue(remaining.filter { $0.hasPrefix("auto-") }.isEmpty, "Prepared worktree must be cleaned up on shutdown: \(remaining)")
    }

    func testHandleOffLockAutomationRunNowRejectsWhenShuttingDown() throws {
        let repo = try initGitRepo()
        let registry = SurfaceRegistry()
        guard case let .snapshot(beforeSnap) = registry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot")
        }
        let beforeSessions = beforeSnap.workspaces.flatMap(\.sessions).count

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: repo.path, workspaceID: nil, agent: "claude", prompt: "manual shutdown", intervalMinutes: 0,
            schedule: .manual,
            options: AutomationOptions(workspaceMode: "worktree", baseBranch: "main")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        registry.prepareForShutdown()

        let exp = expectation(description: "handleOffLock shutdown")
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
        wait(for: [exp], timeout: 5.0)
        guard case let .error(msg) = replyBox.value else {
            return XCTFail("Expected .error, got \(String(describing: replyBox.value))")
        }
        XCTAssertEqual(msg, "Daemon shutting down")

        guard case let .snapshot(snap) = registry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot")
        }
        XCTAssertEqual(snap.workspaces.flatMap(\.sessions).count, beforeSessions)
        let wtBase = repo.appendingPathComponent(".kouen-worktrees")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: wtBase.path)) ?? []
        XCTAssertTrue(remaining.filter { $0.hasPrefix("auto-") }.isEmpty)
    }
}
