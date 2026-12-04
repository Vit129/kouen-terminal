import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

/// Drives `SurfaceRegistry.handle(_:)` directly (no socket). Each test runs against an
/// isolated `KOUEN_HOME` temp dir so it never touches real session state. Creating a
/// registry forks the default snapshot's shell; tests don't depend on shell output.
final class SurfaceRegistryTests: XCTestCase {
    private var root: URL?
    private var previousHome: String?
    private var previousShell: String?

    func test_TS_2321_BE_UT_outputMonitorRecordsPTYOutput() {
        let registry = SurfaceRegistry()
        let key = UUID().uuidString
        XCTAssertNil(registry.surfaceIdleTime(for: key))
        registry.noteSurfaceOutput(surfaceKey: key, data: Data("prompt> ".utf8))
        XCTAssertNotNil(registry.surfaceIdleTime(for: key))
        registry.stopMonitoring()
    }

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        previousShell = getenv("SHELL").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func test_TS_0004_BE_IT_TickPreservesLegacyFeatureStateAndWorktree() throws {
        let legacy = KouenPaths.applicationSupport.appendingPathComponent("features.json")
        let repo = try XCTUnwrap(root).appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Test Runner", "-c", "user.email=test@example.com",
             "commit", "--allow-empty", "-qm", "initial"],
        ] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            git.arguments = ["git"] + arguments
            git.currentDirectoryURL = repo
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0, arguments.joined(separator: " "))
        }
        let manager = WorktreeManager()
        let worktree = try XCTUnwrap(manager.create(
            repoPath: repo.path, sessionID: "legacy", branch: "feature", baseRef: "main"
        ))
        XCTAssertTrue(manager.isMergedOrSquashed(repoPath: repo.path, branch: "feature", base: "main"))
        XCTAssertFalse(manager.isDirty(worktreePath: worktree))
        let record: [[String: Any]] = [[
            "id": UUID().uuidString, "slug": "legacy", "repoPath": repo.path,
            "phase": "dev", "gates": [], "tasks": [], "worktreePath": worktree,
            "branch": "feature", "baseBranch": "main", "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z"
        ]]
        let contents = try JSONSerialization.data(withJSONObject: record)
        let registry = SurfaceRegistry()
        defer { registry.stopMonitoring() }
        registry.tickAutomations()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))

        try contents.write(to: legacy)
        let restarted = SurfaceRegistry()
        defer { restarted.stopMonitoring() }
        restarted.tickAutomations()
        guard case let .worktrees(worktrees) = restarted.handle(.worktreeList(repoPath: repo.path)) else {
            return XCTFail("Expected worktree list")
        }
        XCTAssertTrue(worktrees.contains { $0.branch == "feature" })
        XCTAssertEqual(try Data(contentsOf: legacy), contents)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("agent-memory").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: worktree).appendingPathComponent("agent-memory").path
        ))
    }

    func testPingReturnsPong() {
        guard case .pong = SurfaceRegistry().handle(.ping) else { return XCTFail("expected pong") }
    }

    /// tmux `show-messages`: display-message lines accumulate in a capped ring.
    func testShowMessagesReturnsCappedLog() {
        let registry = SurfaceRegistry()
        guard case let .text(empty) = registry.handle(.showMessages) else { return XCTFail("expected text") }
        XCTAssertTrue(empty.isEmpty)
        for index in 0 ..< 55 {
            _ = registry.handle(.displayMessage(format: "msg-\(index)"))
        }
        guard case let .text(log) = registry.handle(.showMessages) else { return XCTFail("expected text") }
        let lines = log.split(separator: "\n")
        XCTAssertEqual(lines.count, 50, "ring caps at 50")
        XCTAssertTrue(lines.last?.contains("msg-54") ?? false, "most recent last")
        XCTAssertFalse(log.contains("msg-0"), "oldest evicted")
    }

    /// `remain-on-exit` (default on): a naturally exited pane is retained, but its
    /// live-looking metadata must be cleared — waiting status/notification reset, agent
    /// cleared, exit status recorded — and a revival via `ensureSurface` clears the exit
    /// status again. Regression for the exit path unregistering detector state without
    /// ever touching the snapshot (stale agent/notification on a dead pane; exitStatus
    /// was dead code).
    func testRetainedDeadPaneClearsMetadataAndRecordsExitStatus() throws {
        try skipUnlessLiveDaemonTests() // depends on the spawned shell executing `exit 3`
        let registry = SurfaceRegistry()
        guard case let .surfaces(initial) = registry.handle(.listSurfaces), let target = initial.first else {
            return XCTFail("expected a default surface")
        }
        let sid = target.surfaceID

        func tab() -> Tab? {
            registry.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
                .first { $0.rootPane.allSurfaceIDs().map(\.uuidString).contains(sid) }
        }

        // Put live-looking metadata on the tab, as an agent flow would.
        _ = registry.handle(.notify(surfaceID: sid, title: "Agent", body: "Needs approval"))
        XCTAssertEqual(tab()?.status, .waiting)
        XCTAssertNotNil(tab()?.notificationText)

        // Let the shell come up, then exit with a known code.
        usleep(400_000)
        _ = registry.handle(.sendData(surfaceID: sid, data: Data("exit 3\n".utf8), origin: .human))
        var deadTab: Tab?
        for _ in 0 ..< 100 {
            if let candidate = tab(), candidate.exitStatus != nil { deadTab = candidate; break }
            usleep(100_000)
        }
        let dead = try XCTUnwrap(deadTab, "retained pane should record an exit status")
        XCTAssertEqual(dead.exitStatus, 3)
        XCTAssertEqual(dead.status, .idle, "waiting status must not survive the pane's death")
        XCTAssertNil(dead.notificationText, "notification must not survive the pane's death")
        XCTAssertNil(dead.agent, "agent metadata must not survive the pane's death")

        // Revival clears the exit status.
        guard case .ok = registry.handle(.ensureSurface(
            surfaceID: sid, cwd: NSTemporaryDirectory(), shell: nil, rows: 24, cols: 80, scrollbackBytes: nil
        )) else { return XCTFail("expected ensureSurface to revive the pane") }
        XCTAssertNil(tab()?.exitStatus, "revival must clear the recorded exit status")
    }

    /// Regression (BH-009): `respawn-pane` is the canonical verb for reviving a dead
    /// `remain-on-exit` pane, but it used to hard-fail "Surface not found" because the RealPty was
    /// already dropped from `sessions` on the natural exit. It must instead recreate the surface.
    func testRespawnPaneRevivesNaturallyExitedRemainOnExitPane() throws {
        try skipUnlessLiveDaemonTests() // depends on the spawned shell executing `exit`
        let registry = SurfaceRegistry()
        guard case let .surfaces(initial) = registry.handle(.listSurfaces), let target = initial.first else {
            return XCTFail("expected a default surface")
        }
        let sid = target.surfaceID
        func tab() -> Tab? {
            registry.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
                .first { $0.rootPane.allSurfaceIDs().map(\.uuidString).contains(sid) }
        }

        func killAndAwaitDeath() -> Bool {
            usleep(400_000)
            _ = registry.handle(.sendData(surfaceID: sid, data: Data("exit 5\n".utf8), origin: .human))
            for _ in 0 ..< 100 {
                if tab()?.exitStatus != nil { return true }
                usleep(100_000)
            }
            return false
        }

        XCTAssertTrue(killAndAwaitDeath(), "the pane must be retained with an exit status")

        // Dead-revive, keep-history path: must succeed and clear the exit status (not "Surface not found").
        guard case .ok = registry.handle(.respawnPane(surfaceID: sid, keepHistory: true)) else {
            return XCTFail("respawn-pane must revive a dead remain-on-exit pane")
        }
        XCTAssertNil(tab()?.exitStatus, "respawn revival must clear the recorded exit status")

        // Kill it again, then exercise the dead-revive `-k` (clear-history) branch specifically.
        XCTAssertTrue(killAndAwaitDeath(), "the revived pane must die again on a second exit")
        guard case .ok = registry.handle(.respawnPane(surfaceID: sid, keepHistory: false)) else {
            return XCTFail("respawn-pane -k must revive a dead pane (clearing history)")
        }
        XCTAssertNil(tab()?.exitStatus, "respawn -k revival must clear the recorded exit status")
    }

    /// Scoped option reads resolve by exact target (falling back only toward broader scopes),
    /// so a nil-target non-global option is stored but unreachable by every read path. The
    /// daemon must reject it rather than persist a dead entry.
    func testScopedSetOptionWithoutTargetIsRejected() {
        let registry = SurfaceRegistry()
        guard case .error = registry.handle(.setOption(scope: "tab", target: nil, key: "status", rawValue: "off")) else {
            return XCTFail("expected error for a nil-target scoped option")
        }
        // Global without a target and scoped WITH a target both remain accepted.
        guard case .ok = registry.handle(.setOption(scope: "global", target: nil, key: "status", rawValue: "off")) else {
            return XCTFail("expected ok for a global option")
        }
        guard case .ok = registry.handle(.setOption(scope: "tab", target: UUID().uuidString, key: "status", rawValue: "off")) else {
            return XCTFail("expected ok for a targeted tab option")
        }
    }

    func testRevisionMatchesSnapshotAndAdvancesOnMutation() {
        let registry = SurfaceRegistry()
        // The lightweight accessor must agree with the full snapshot's revision...
        XCTAssertEqual(registry.revision, registry.snapshot.revision)
        let before = registry.revision
        let wsID = registry.snapshot.activeWorkspaceID!
        guard case .tabID = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp")) else {
            return XCTFail("expected tabID")
        }
        // ...and advance after a mutating commit, still matching the snapshot.
        XCTAssertGreaterThan(registry.revision, before)
        XCTAssertEqual(registry.revision, registry.snapshot.revision)
    }

    func testSurfaceTelemetryMatchesListSurfacesAndTracksNewSurfaces() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(before) = registry.handle(.listSurfaces) else {
            return XCTFail("expected surfaces")
        }
        // surfaceCount (summed off-lock after a ref snapshot) agrees with listSurfaces;
        // scrollback bytes are a non-negative aggregate.
        XCTAssertEqual(registry.surfaceTelemetry.surfaceCount, before.count)
        XCTAssertGreaterThanOrEqual(registry.surfaceTelemetry.scrollbackBytes, 0)

        let wsID = registry.snapshot.activeWorkspaceID!
        _ = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp"))
        guard case let .surfaces(after) = registry.handle(.listSurfaces) else {
            return XCTFail("expected surfaces")
        }
        XCTAssertEqual(after.count, before.count + 1)
        XCTAssertEqual(registry.surfaceTelemetry.surfaceCount, after.count)
    }

    func testNewWorkspaceTabAndSelectMutateSnapshotAndBumpRevision() {
        let registry = SurfaceRegistry()
        let startRevision = registry.snapshot.revision

        guard case let .workspaceID(wsID) = registry.handle(.newWorkspace(name: "api")) else {
            return XCTFail("expected workspaceID")
        }
        guard case let .tabID(tabID) = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp")) else {
            return XCTFail("expected tabID")
        }
        guard case .ok = registry.handle(.selectTab(workspaceID: wsID, tabID: tabID)) else {
            return XCTFail("expected ok")
        }

        XCTAssertTrue(registry.snapshot.workspaces.contains { $0.id == wsID })
        XCTAssertEqual(registry.snapshot.activeWorkspaceID, wsID)
        XCTAssertGreaterThan(registry.snapshot.revision, startRevision)
    }

    func testNewTabUsesConfiguredShellWhenProvided() throws {
        let registry = SurfaceRegistry()
        let fish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let wsID = registry.snapshot.activeWorkspaceID!

        guard case let .tabID(tabID) = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp", shell: fish.path)) else {
            return XCTFail("expected tabID")
        }

        let surfaceID = try XCTUnwrap(firstSurfaceID(for: tabID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), fish.path)
        XCTAssertEqual(ShellLaunchProfile.make(shell: fish.path).arguments, ["--features=no-query-term", "-l"])
    }

    func testNewSessionUsesConfiguredShellWhenProvided() throws {
        let registry = SurfaceRegistry()
        let fish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let wsID = registry.snapshot.activeWorkspaceID!

        guard case let .sessionID(sessionID) = registry.handle(.newSession(workspaceID: wsID, cwd: "/tmp", name: "fish", shell: fish.path)) else {
            return XCTFail("expected sessionID")
        }

        let surfaceID = try XCTUnwrap(firstSurfaceID(forSession: sessionID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), fish.path)
        XCTAssertEqual(ShellLaunchProfile.make(shell: fish.path).arguments, ["--features=no-query-term", "-l"])
    }

    func testNewTabInWorkspaceUsesConfiguredShellWhenProvided() throws {
        let registry = SurfaceRegistry()
        let fish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let workspaceName = try XCTUnwrap(registry.snapshot.activeWorkspace?.name)

        guard case let .tabID(tabID) = registry.handle(.newTabInWorkspace(named: workspaceName, cwd: "/tmp", shell: fish.path)) else {
            return XCTFail("expected tabID")
        }

        let surfaceID = try XCTUnwrap(firstSurfaceID(for: tabID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), fish.path)
        XCTAssertEqual(ShellLaunchProfile.make(shell: fish.path).arguments, ["--features=no-query-term", "-l"])
    }

    func testNewSplitUsesConfiguredShellWhenProvided() throws {
        let registry = SurfaceRegistry()
        let fish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let tab = try XCTUnwrap(registry.snapshot.activeWorkspace?.activeTab)
        let paneID = try XCTUnwrap(tab.rootPane.allPaneIDs().first)

        guard case let .paneID(newPaneID) = registry.handle(.newSplit(tabID: tab.id, paneID: paneID, direction: .vertical, shell: fish.path)) else {
            return XCTFail("expected paneID")
        }

        let surfaceID = try XCTUnwrap(surfaceID(forPaneID: newPaneID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), fish.path)
        XCTAssertEqual(ShellLaunchProfile.make(shell: fish.path).arguments, ["--features=no-query-term", "-l"])
    }

    /// The split pane must open in the tab's Kouen-created worktree, not the shell's repo root.
    /// End-to-end through `handle(.newSplit)`: resolve cwd → spawn → live shell cwd.
    func testNewSplitInheritsTabWorktreePath() throws {
        let registry = SurfaceRegistry()
        let shell = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let worktree = try XCTUnwrap(root).appendingPathComponent("wt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let canonicalWorktree = worktree.resolvingSymlinksInPath().path
        let wsID = try XCTUnwrap(registry.snapshot.activeWorkspaceID)

        guard case let .sessionID(sessionID) = registry.handle(.newSession(
            workspaceID: wsID, cwd: "/tmp", name: "agent", shell: shell.path, worktreePath: worktree.path
        )) else {
            return XCTFail("expected sessionID")
        }
        let tab = try XCTUnwrap(
            registry.snapshot.workspaces.flatMap(\.sessions).first { $0.id == sessionID }?.activeTab
        )
        let paneID = try XCTUnwrap(tab.rootPane.allPaneIDs().first)

        guard case let .paneID(newPaneID) = registry.handle(
            .newSplit(tabID: tab.id, paneID: paneID, direction: .vertical, shell: shell.path)
        ) else {
            return XCTFail("expected paneID")
        }

        let surfaceID = try XCTUnwrap(surfaceID(forPaneID: newPaneID, in: registry.snapshot))
        // The child `chdir`s during fork/spawn; poll briefly rather than assume it has landed.
        var spawnedCwd: String?
        for _ in 0 ..< 50 {
            spawnedCwd = registry.spawnedCwdForTesting(surfaceID: surfaceID.uuidString)
            if (spawnedCwd as NSString?)?.resolvingSymlinksInPath == canonicalWorktree { break }
            usleep(100_000)
        }
        XCTAssertEqual(
            (spawnedCwd as NSString?)?.resolvingSymlinksInPath,
            canonicalWorktree,
            "split pane must open in the tab's worktree, not the shell's repo root"
        )
    }

    /// An explicit `cwd` on `.newSplit` (worktree picker) wins over the tab's worktree path.
    func testNewSplitExplicitCwdWinsOverTabWorktreePath() throws {
        let registry = SurfaceRegistry()
        let shell = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let base = try XCTUnwrap(root)
        let tabWorktree = base.appendingPathComponent("wt-tab-\(UUID().uuidString)", isDirectory: true)
        let chosen = base.appendingPathComponent("wt-chosen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tabWorktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let canonicalChosen = chosen.resolvingSymlinksInPath().path
        let wsID = try XCTUnwrap(registry.snapshot.activeWorkspaceID)

        guard case let .sessionID(sessionID) = registry.handle(.newSession(
            workspaceID: wsID, cwd: "/tmp", name: "agent", shell: shell.path, worktreePath: tabWorktree.path
        )) else {
            return XCTFail("expected sessionID")
        }
        let tab = try XCTUnwrap(
            registry.snapshot.workspaces.flatMap(\.sessions).first { $0.id == sessionID }?.activeTab
        )
        let paneID = try XCTUnwrap(tab.rootPane.allPaneIDs().first)

        guard case let .paneID(newPaneID) = registry.handle(
            .newSplit(tabID: tab.id, paneID: paneID, direction: .vertical, shell: shell.path, cwd: chosen.path)
        ) else {
            return XCTFail("expected paneID")
        }

        let surfaceID = try XCTUnwrap(surfaceID(forPaneID: newPaneID, in: registry.snapshot))
        var spawnedCwd: String?
        for _ in 0 ..< 50 {
            spawnedCwd = registry.spawnedCwdForTesting(surfaceID: surfaceID.uuidString)
            if (spawnedCwd as NSString?)?.resolvingSymlinksInPath == canonicalChosen { break }
            usleep(100_000)
        }
        XCTAssertEqual((spawnedCwd as NSString?)?.resolvingSymlinksInPath, canonicalChosen)
    }

    func testInvalidConfiguredSplitShellFallsBackToExecutableShell() throws {
        let registry = SurfaceRegistry()
        let invalidShell = "/tmp/kouen-missing-split-shell-\(UUID().uuidString)"
        let tab = try XCTUnwrap(registry.snapshot.activeWorkspace?.activeTab)
        let paneID = try XCTUnwrap(tab.rootPane.allPaneIDs().first)

        guard case let .paneID(newPaneID) = registry.handle(.newSplit(tabID: tab.id, paneID: paneID, direction: .vertical, shell: invalidShell)) else {
            return XCTFail("expected paneID")
        }

        let surfaceID = try XCTUnwrap(surfaceID(forPaneID: newPaneID, in: registry.snapshot))
        let launchedShell = try XCTUnwrap(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString))
        XCTAssertNotEqual(launchedShell, invalidShell)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: launchedShell))
    }

    func testInvalidConfiguredShellFallsBackToExecutableShell() throws {
        let registry = SurfaceRegistry()
        let invalidShell = "/tmp/kouen-missing-shell-\(UUID().uuidString)"
        let wsID = registry.snapshot.activeWorkspaceID!

        guard case let .tabID(tabID) = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp", shell: invalidShell)) else {
            return XCTFail("expected tabID")
        }

        let surfaceID = try XCTUnwrap(firstSurfaceID(for: tabID, in: registry.snapshot))
        let launchedShell = try XCTUnwrap(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString))
        XCTAssertNotEqual(launchedShell, invalidShell)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: launchedShell))
    }

    func testColdStartUsesPersistedDefaultShellBeforeDaemonShell() throws {
        let daemonShell = try makeExecutable(named: "daemon-zsh", contents: "#!/bin/sh\nsleep 2\n")
        let defaultFish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        setenv("SHELL", daemonShell.path, 1)
        try saveSettings(defaultShell: defaultFish.path)

        let registry = SurfaceRegistry()

        let surfaceID = try XCTUnwrap(registry.snapshot.activeWorkspace?.activeTab?.rootPane.allSurfaceIDs().first)
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), defaultFish.path)
    }

    func testNilAndEmptyShellIPCSurfacesUsePersistedDefaultShell() throws {
        let daemonShell = try makeExecutable(named: "daemon-zsh", contents: "#!/bin/sh\nsleep 2\n")
        let defaultFish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        setenv("SHELL", daemonShell.path, 1)
        try saveSettings(defaultShell: defaultFish.path)
        let registry = SurfaceRegistry()

        guard case let .surfaceID(nilShellSurfaceID) = registry.handle(.createSurface(cwd: "/tmp", shell: nil)) else {
            return XCTFail("expected surfaceID")
        }
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: nilShellSurfaceID), defaultFish.path)

        let emptyShellSurfaceID = UUID().uuidString
        guard case .ok = registry.handle(.ensureSurface(surfaceID: emptyShellSurfaceID, cwd: "/tmp", shell: "", rows: 24, cols: 80, scrollbackBytes: nil)) else {
            return XCTFail("expected ok")
        }
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: emptyShellSurfaceID), defaultFish.path)
    }

    func testRestoredSnapshotSurfacesUsePersistedDefaultShell() throws {
        let daemonShell = try makeExecutable(named: "daemon-zsh", contents: "#!/bin/sh\nsleep 2\n")
        let defaultFish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        setenv("SHELL", daemonShell.path, 1)
        try saveSettings(defaultShell: defaultFish.path)

        let firstTab = Tab(cwd: "/tmp")
        let secondTab = Tab(cwd: "/tmp")
        let session = SessionGroup(tabs: [firstTab, secondTab], activeTabID: firstTab.id)
        let workspace = Workspace(name: "restored", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let registry = SurfaceRegistry()

        for surfaceID in [firstTab, secondTab].flatMap({ $0.rootPane.allSurfaceIDs() }) {
            XCTAssertEqual(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString), defaultFish.path)
        }
    }

    func testExplicitShellIPCSurfacesAreNotReplacedByPersistedDefaultShell() throws {
        let daemonShell = try makeExecutable(named: "daemon-zsh", contents: "#!/bin/sh\nsleep 2\n")
        let defaultFish = try makeExecutable(named: "fish", contents: "#!/bin/sh\nsleep 2\n")
        let explicitShell = try makeExecutable(named: "explicit-shell", contents: "#!/bin/sh\nsleep 2\n")
        setenv("SHELL", daemonShell.path, 1)
        try saveSettings(defaultShell: defaultFish.path)
        let registry = SurfaceRegistry()
        let wsID = try XCTUnwrap(registry.snapshot.activeWorkspaceID)

        guard case let .tabID(tabID) = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp", shell: explicitShell.path)) else {
            return XCTFail("expected tabID")
        }
        let tabSurfaceID = try XCTUnwrap(firstSurfaceID(for: tabID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: tabSurfaceID.uuidString), explicitShell.path)

        guard case let .sessionID(sessionID) = registry.handle(.newSession(workspaceID: wsID, cwd: "/tmp", name: "explicit", shell: explicitShell.path)) else {
            return XCTFail("expected sessionID")
        }
        let sessionSurfaceID = try XCTUnwrap(firstSurfaceID(forSession: sessionID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: sessionSurfaceID.uuidString), explicitShell.path)

        let tab = try XCTUnwrap(registry.snapshot.activeWorkspace?.activeTab)
        let paneID = try XCTUnwrap(tab.rootPane.allPaneIDs().first)
        guard case let .paneID(newPaneID) = registry.handle(.newSplit(tabID: tab.id, paneID: paneID, direction: .vertical, shell: explicitShell.path)) else {
            return XCTFail("expected paneID")
        }
        let splitSurfaceID = try XCTUnwrap(surfaceID(forPaneID: newPaneID, in: registry.snapshot))
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: splitSurfaceID.uuidString), explicitShell.path)

        guard case let .surfaceID(createdSurfaceID) = registry.handle(.createSurface(cwd: "/tmp", shell: explicitShell.path)) else {
            return XCTFail("expected surfaceID")
        }
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: createdSurfaceID), explicitShell.path)

        let ensuredSurfaceID = UUID().uuidString
        guard case .ok = registry.handle(.ensureSurface(surfaceID: ensuredSurfaceID, cwd: "/tmp", shell: explicitShell.path, rows: 24, cols: 80, scrollbackBytes: nil)) else {
            return XCTFail("expected ok")
        }
        XCTAssertEqual(registry.launchedShellForTesting(surfaceID: ensuredSurfaceID), explicitShell.path)
    }

    func testInvalidPersistedDefaultShellFallsBackToDaemonShellForColdStart() throws {
        let daemonShell = try makeExecutable(named: "daemon-zsh", contents: "#!/bin/sh\nsleep 2\n")
        let invalidDefaultShell = try XCTUnwrap(root).appendingPathComponent("missing-default-shell")
        setenv("SHELL", daemonShell.path, 1)
        try saveSettings(defaultShell: invalidDefaultShell.path)

        let registry = SurfaceRegistry()

        let surfaceID = try XCTUnwrap(registry.snapshot.activeWorkspace?.activeTab?.rootPane.allSurfaceIDs().first)
        let launchedShell = try XCTUnwrap(registry.launchedShellForTesting(surfaceID: surfaceID.uuidString))
        XCTAssertEqual(launchedShell, daemonShell.path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: launchedShell))
    }

    func testNotifyMarksExactlyOneTabWaiting() {
        let registry = SurfaceRegistry()
        let wsID = registry.snapshot.activeWorkspaceID!
        _ = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp"))

        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected at least one surface")
        }
        guard case .ok = registry.handle(.notify(surfaceID: target.surfaceID, title: "Agent", body: "Approve?")) else {
            return XCTFail("expected ok")
        }

        let waiting = registry.snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .filter { $0.status == .waiting }
        XCTAssertEqual(waiting.count, 1, "notify must mark exactly the one matching tab")
    }

    private func makeExecutable(named name: String, contents: String) throws -> URL {
        let directory = try XCTUnwrap(root).appendingPathComponent("bin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func saveSettings(defaultShell: String) throws {
        var settings = KouenSettings(defaultShell: defaultShell)
        settings.customBackgroundHex = "#000000"
        settings.importedConfigSignature = TerminalConfigImporter.load()?.signature
        try settings.save()
    }

    private func surfaceID(forPaneID paneID: PaneID, in snapshot: SessionSnapshot) -> SurfaceID? {
        snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .flatMap { $0.rootPane.allLeaves() }
            .first { $0.id == paneID }?
            .surfaceID
    }

    private func firstSurfaceID(for tabID: TabID, in snapshot: SessionSnapshot) -> SurfaceID? {
        snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .first { $0.id == tabID }?
            .rootPane
            .allSurfaceIDs()
            .first
    }

    private func firstSurfaceID(forSession sessionID: SessionID, in snapshot: SessionSnapshot) -> SurfaceID? {
        snapshot.workspaces
            .flatMap(\.sessions)
            .first { $0.id == sessionID }?
            .tabs
            .first?
            .rootPane
            .allSurfaceIDs()
            .first
    }

    func testReorderTabViaHandleReordersWithinSession() {
        let registry = SurfaceRegistry()
        let wsID = registry.snapshot.activeWorkspaceID!
        _ = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp/a"))
        _ = registry.handle(.newTab(workspaceID: wsID, cwd: "/tmp/b"))

        let tabs = registry.snapshot.activeWorkspace!.activeSession!.tabs
        XCTAssertEqual(tabs.count, 3)
        let firstID = tabs[0].id

        guard case .ok = registry.handle(.reorderTab(workspaceID: wsID, tabID: firstID, toIndex: 2)) else {
            return XCTFail("expected ok")
        }
        XCTAssertEqual(registry.snapshot.activeWorkspace?.activeSession?.tabs.last?.id, firstID)
    }

    func testUnknownTabReturnsError() {
        guard case .error = SurfaceRegistry().handle(.selectTab(workspaceID: UUID(), tabID: UUID())) else {
            return XCTFail("expected error for unknown tab")
        }
    }

    func testListSurfacesMapsSnapshot() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces) else {
            return XCTFail("expected surfaces")
        }
        XCTAssertFalse(surfaces.isEmpty)
        let snapshotSurfaces = registry.snapshot.workspaces
            .flatMap { $0.sessions.flatMap { $0.tabs.flatMap { $0.rootPane.allSurfaceIDs() } } }
            .map(\.uuidString)
        XCTAssertEqual(Set(surfaces.map(\.surfaceID)), Set(snapshotSurfaces))
    }

    // MARK: - list-agents request/response

    func testListAgentsIsEmptyUntilAnAgentIsDetected() {
        let registry = SurfaceRegistry()
        guard case let .agents(agents) = registry.handle(.listAgents) else {
            return XCTFail("expected agents")
        }
        XCTAssertTrue(agents.isEmpty, "no agents until the scanner reports one")
    }

    func testListAgentsReflectsAppliedAgentChange() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        // Drive the same path the AgentScanner uses to write agent state into the snapshot.
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 99, activity: .working)),
        ])

        guard case let .agents(agents) = registry.handle(.listAgents) else {
            return XCTFail("expected agents")
        }
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0].kind, .claudeCode)
        XCTAssertEqual(agents[0].activity, .working)
        XCTAssertEqual(agents[0].surfaceID, target.surfaceID)
        XCTAssertFalse(agents[0].waiting, "a working agent that hasn't notified is not waiting")
    }

    func testNotifyFlipsAgentWaitingInListAgents() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 7, activity: .awaiting)),
        ])
        guard case .ok = registry.handle(.notify(surfaceID: target.surfaceID, title: "Codex", body: "Approve?")) else {
            return XCTFail("expected ok")
        }

        guard case let .agents(agents) = registry.handle(.listAgents) else {
            return XCTFail("expected agents")
        }
        XCTAssertEqual(agents.count, 1)
        XCTAssertTrue(agents[0].waiting, "notify marks the tab .waiting, which must surface as waiting")
        XCTAssertEqual(agents[0].notificationText, "Approve?")
    }

    func testTransitionToWorkingClearsStaleWaitingStatus() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        // Agent stops and notifies → tab goes .waiting (the stop-hook path).
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 7, activity: .idle)),
        ])
        guard case .ok = registry.handle(.notify(surfaceID: target.surfaceID, title: "Codex", body: "Done")) else {
            return XCTFail("expected ok")
        }
        XCTAssertEqual(statusOfTab(backing: target.surfaceID, in: registry), .waiting)

        // The agent starts a new turn (idle → working): the stale waiting must clear,
        // otherwise it suppresses the tab's working indicator for the whole turn.
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 7, activity: .working)),
        ])
        XCTAssertEqual(statusOfTab(backing: target.surfaceID, in: registry), .idle)

        // A steady working stream must not keep rewriting the status.
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .codex, executable: "/bin/codex", pid: 7, activity: .working)),
        ])
        XCTAssertEqual(statusOfTab(backing: target.surfaceID, in: registry), .idle)
    }

    /// P46 Pillar 6 gap 1: a tab marked `.waiting` by the raw-PTY prompt-detection path (not the
    /// `applyAgentChanges`/OSC path `testTransitionToWorkingClearsStaleWaitingStatus` covers) must
    /// self-clear once the agent resumes producing unrelated output on its own — otherwise the
    /// amber beacon stays stuck for the rest of the turn. Drives `noteSurfaceOutput`/`processMonitors`
    /// directly (both `internal` for exactly this reason) instead of a real PTY + timer.
    func testSilentResumeAfterPromptClearsStaleWaitingStatus() {
        let registry = SurfaceRegistry()
        // Drive `processMonitors()` manually and deterministically — the real 0.5s background
        // timer would otherwise race our own calls and consume `sawOutput`/`trailingOutput`
        // between them.
        registry.stopMonitoring()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        let key = target.surfaceID

        // The default surface runs a real shell. Wait for its startup output (rc files, first prompt)
        // to land and settle before injecting the test prompt — arriving after the prompt, it would
        // both push the prompt out of the trailing tail and reset the idle clock.
        let startupDeadline = Date().addingTimeInterval(5.0)
        while Date() < startupDeadline {
            if let idle = registry.surfaceIdleTime(for: key), idle >= 0.4 {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        registry.resetTrailingOutput(surfaceKey: key)

        // Agent prints a confirmation prompt, then falls silent for >= 0.4s.
        registry.noteSurfaceOutput(surfaceKey: key, data: Data("Proceed? [y/N] ".utf8))
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && statusOfTab(backing: key, in: registry) != .waiting {
            Thread.sleep(forTimeInterval: 0.05)
            registry.processMonitors()
        }
        XCTAssertEqual(statusOfTab(backing: key, in: registry), .waiting, "prompt signature must mark the tab waiting")

        // A steady stream of matching output must not re-fire / stay stuck re-matching.
        registry.processMonitors()
        XCTAssertEqual(statusOfTab(backing: key, in: registry), .waiting)

        // The agent resumes on its own (no OSC 9;4, no human answered it) and prints unrelated
        // output — the stale waiting badge must clear on the very next tick.
        registry.noteSurfaceOutput(surfaceKey: key, data: Data("Running tests...\n".utf8))
        registry.processMonitors()
        XCTAssertNotEqual(statusOfTab(backing: key, in: registry), .waiting, "silent resume must self-clear the stale waiting status")
    }

    /// P46 Pillar 6 gap 3: an automation write landing right after a human keystroke on the same
    /// surface must be rejected instead of interleaving with it, but a human write is never
    /// blocked, and automation is free once the debounce window has actually elapsed.
    func testAutomationWriteRejectedWithinHumanDebounceWindow() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        let key = target.surfaceID

        // A human write is never rejected, regardless of prior state.
        guard case .ok = registry.handle(.send(surfaceID: key, text: "human\n", origin: .human)) else {
            return XCTFail("a human write must always be accepted")
        }

        // An automation write landing immediately after must be rejected — the human is
        // presumed still active on this surface.
        guard case let .error(message) = registry.handle(.send(surfaceID: key, text: "automation\n", origin: .automation)) else {
            return XCTFail("an automation write inside the debounce window must be rejected")
        }
        XCTAssertTrue(message.lowercased().contains("locked"), "rejection must explain why: \(message)")

        // Once the debounce window has elapsed, automation is free to write again.
        Thread.sleep(forTimeInterval: 1.6)
        guard case .ok = registry.handle(.send(surfaceID: key, text: "automation\n", origin: .automation)) else {
            return XCTFail("automation must be allowed once the human debounce window has elapsed")
        }
    }

    /// P46 Phase 3 (Main Branch & Dirty Tree Guard): an automation write must be refused when
    /// the target tab sits directly on a protected branch (main/master/develop) with no worktree
    /// isolation — but a human write to the exact same tab is never blocked (guarding automation
    /// is the point; a human is always free to work on main directly if they choose to).
    func testAutomationWriteRefusedOnProtectedBranchWithoutWorktree() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        guard let match = registry.snapshot.workspaces
            .compactMap({ ws -> (workspaceID: UUID, sessionID: UUID, tabID: UUID)? in
                for session in ws.sessions {
                    for tab in session.tabs where tab.rootPane.allSurfaceIDs().contains(UUID(uuidString: target.surfaceID)!) {
                        return (ws.id, session.id, tab.id)
                    }
                }
                return nil
            }).first
        else { return XCTFail("expected to locate the default tab") }

        guard case .ok = registry.handle(.updateTabGitBranch(workspaceID: match.workspaceID, tabID: match.tabID, branch: "main")) else {
            return XCTFail("expected ok setting gitBranch")
        }

        guard case let .error(message) = registry.handle(.send(surfaceID: target.surfaceID, text: "rm -rf /\n", origin: .automation)) else {
            return XCTFail("expected an automation write on unprotected 'main' to be refused")
        }
        XCTAssertTrue(message.lowercased().contains("protected branch"), "rejection must explain why: \(message)")

        // The identical write succeeds when it's the human's own input.
        guard case .ok = registry.handle(.send(surfaceID: target.surfaceID, text: "echo hi\n", origin: .human)) else {
            return XCTFail("a human write on main must never be blocked by this guard")
        }
    }

    /// P46 Phase 3 follow-up (Dirty Tree half of the guard): an automation write must be refused
    /// when the target tab's cwd has uncommitted changes and no worktree isolation, even on a
    /// perfectly ordinary (non-protected) branch — clobbering in-progress uncommitted work is the
    /// risk, not the branch name. A clean tree on the same setup must be allowed. Two separate
    /// directories (not the same one checked twice) — the guard's dirty-check is TTL-cached, so
    /// re-checking the SAME path immediately after dirtying it could still read the stale
    /// "clean" result rather than proving anything about the guard itself.
    func testAutomationWriteRefusedOnDirtyTreeWithoutWorktree() throws {
        func makeRepo(dirty: Bool) throws -> String {
            let dir = NSTemporaryDirectory() + "kouen-dirty-guard-\(UUID().uuidString.prefix(8))"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            func shell(_ command: String) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/bash")
                p.arguments = ["-c", command]
                p.currentDirectoryURL = URL(fileURLWithPath: dir)
                p.standardOutput = Pipe(); p.standardError = Pipe()
                try? p.run(); p.waitUntilExit()
            }
            shell("git init -q && git config user.email t@t.com && git config user.name T")
            shell("echo v1 > f.txt && git add f.txt && git commit -q -m init")
            if dirty { shell("echo v2 > f.txt") }
            return dir
        }

        let cleanDir = try makeRepo(dirty: false)
        let dirtyDir = try makeRepo(dirty: true)
        defer {
            try? FileManager.default.removeItem(atPath: cleanDir)
            try? FileManager.default.removeItem(atPath: dirtyDir)
        }

        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        guard case .ok = registry.handle(.updateTabCwd(surfaceID: target.surfaceID, path: cleanDir)) else {
            return XCTFail("expected ok setting cwd")
        }
        guard case .ok = registry.handle(.send(surfaceID: target.surfaceID, text: "echo clean\n", origin: .automation)) else {
            return XCTFail("a clean, unisolated tree must not be blocked")
        }

        guard case let .snapshot(snap) = registry.handle(.getSnapshot),
              let ws = snap.activeWorkspaceID
        else { return XCTFail("expected a workspace") }
        guard case let .tabID(newTabID) = registry.handle(.newTab(workspaceID: ws, cwd: dirtyDir, shell: nil)) else {
            return XCTFail("expected a new tab")
        }
        guard let dirtySurfaceID = registry.snapshot.workspaces
            .flatMap({ $0.sessions.flatMap(\.tabs) })
            .first(where: { $0.id == newTabID })?
            .rootPane.allSurfaceIDs().first?.uuidString
        else { return XCTFail("expected the new tab's surface") }

        guard case let .error(message) = registry.handle(.send(surfaceID: dirtySurfaceID, text: "echo dirty\n", origin: .automation)) else {
            return XCTFail("expected an automation write on a dirty, unisolated tree to be refused")
        }
        XCTAssertTrue(message.lowercased().contains("uncommitted"), "rejection must explain why: \(message)")

        guard case .ok = registry.handle(.send(surfaceID: dirtySurfaceID, text: "echo hi\n", origin: .human)) else {
            return XCTFail("a human write must never be blocked by the dirty-tree guard")
        }
    }

    /// P38 Phase B: `applyAgentChanges` must write subagents onto the tab snapshot alongside
    /// the primary agent, and bump the revision so clients actually see the change.
    func testApplyAgentChangesWritesSubagentsOntoTab() {
        let registry = SurfaceRegistry()
        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces), let target = surfaces.first else {
            return XCTFail("expected a default surface")
        }
        let revisionBefore = registry.snapshot.revision
        let sub = AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 200, parentPID: 99)
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 99, activity: .working),
                subagents: [sub]),
        ])

        let tab = registry.snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .first { $0.rootPane.allSurfaceIDs().contains(UUID(uuidString: target.surfaceID)!) }
        XCTAssertEqual(tab?.subagents?.count, 1)
        XCTAssertEqual(tab?.subagents?.first?.pid, 200)
        XCTAssertEqual(tab?.subagents?.first?.parentPID, 99)
        XCTAssertGreaterThan(registry.snapshot.revision, revisionBefore)

        // Subagent list clearing (process exited) must also land.
        registry.applyAgentChanges([
            target.surfaceID: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "/bin/claude", pid: 99, activity: .working),
                subagents: []),
        ])
        let clearedTab = registry.snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .first { $0.rootPane.allSurfaceIDs().contains(UUID(uuidString: target.surfaceID)!) }
        XCTAssertNil(clearedTab?.subagents)
    }

    private func statusOfTab(backing surfaceID: String, in registry: SurfaceRegistry) -> TabStatus? {
        guard let uuid = UUID(uuidString: surfaceID) else { return nil }
        return registry.snapshot.workspaces
            .flatMap { $0.sessions.flatMap(\.tabs) }
            .first { $0.rootPane.allSurfaceIDs().contains(uuid) }?
            .status
    }

    // MARK: - Off-lock metadata refresh (item 3)

    /// After moving the cwd probe off the registry lock, `refreshSurfaceMetadata` must still
    /// update a tab's cwd to the live shell's working directory. Live-gated: it needs the
    /// spawned shell to actually `cd` and `proc_pidinfo` to read its cwd.
    func testRefreshSurfaceMetadataUpdatesTabCwd() throws {
        try skipUnlessLiveDaemonTests()
        let registry = SurfaceRegistry()
        guard case let .surfaces(initial) = registry.handle(.listSurfaces), let target = initial.first else {
            return XCTFail("expected a default surface")
        }
        let sid = target.surfaceID

        func tabCwd() -> String? {
            registry.snapshot.workspaces.flatMap(\.sessions).flatMap(\.tabs)
                .first { $0.rootPane.allSurfaceIDs().map(\.uuidString).contains(sid) }?
                .cwd
        }

        // Drive the live shell into a known directory, then refresh and observe the new cwd.
        let dest = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: FileManager.default.temporaryDirectory, create: true
        )
        defer { try? FileManager.default.removeItem(at: dest) }
        let canonicalDest = dest.resolvingSymlinksInPath().path
        usleep(400_000) // let the shell come up
        // Single-quote the path: on Linux, corelibs-foundation's itemReplacementDirectory is named
        // "(A Document Being Saved By …)" — spaces and parens are a bash syntax error unquoted.
        _ = registry.handle(.sendData(surfaceID: sid, data: Data("cd '\(canonicalDest)'\n".utf8), origin: .human))

        var updated = false
        for _ in 0 ..< 50 {
            registry.refreshSurfaceMetadata()
            if tabCwd().map({ ($0 as NSString).resolvingSymlinksInPath }) == canonicalDest { updated = true; break }
            usleep(100_000)
        }
        XCTAssertTrue(updated, "off-lock refresh must still propagate the live shell's cwd to the tab")
    }

    /// Closing a session must drop its per-session environment so entries don't accumulate in
    /// environment.json forever. Regression for the close paths never calling `clearSession`.
    func testCloseSessionClearsPerSessionEnvironment() throws {
        let registry = SurfaceRegistry()
        let wsID = try XCTUnwrap(registry.snapshot.activeWorkspaceID)
        guard case let .sessionID(sessionID) = registry.handle(
            .newSession(workspaceID: wsID, cwd: "/tmp", name: "env-test", shell: nil)
        ) else { return XCTFail("expected a new session") }

        // Seed a per-session variable.
        guard case .ok = registry.handle(.setEnvironment(sessionID: sessionID, key: "API_KEY", value: "secret")) else {
            return XCTFail("expected set-environment to succeed")
        }
        XCTAssertEqual(registry.environmentStore.resolved(sessionID: sessionID.uuidString)["API_KEY"], "secret")

        // Closing the session must clear its map.
        guard case .ok = registry.handle(.closeSession(sessionID: sessionID)) else {
            return XCTFail("expected close-session to succeed")
        }
        XCTAssertNil(
            registry.environmentStore.resolved(sessionID: sessionID.uuidString)["API_KEY"],
            "a closed session's per-session env must not survive in environment.json"
        )
        XCTAssertTrue(
            registry.environmentStore.entries(sessionID: sessionID.uuidString)
                .allSatisfy { $0.scope != "session" },
            "no per-session entries should remain after the session is closed"
        )
    }

    /// Closing a workspace must clear the per-session environment of every session it held.
    func testCloseWorkspaceClearsPerSessionEnvironment() throws {
        let registry = SurfaceRegistry()
        guard case let .workspaceID(wsID) = registry.handle(.newWorkspace(name: "Env WS")) else {
            return XCTFail("expected a new workspace")
        }
        guard case let .sessionID(sessionID) = registry.handle(
            .newSession(workspaceID: wsID, cwd: "/tmp", name: "ws-env", shell: nil)
        ) else { return XCTFail("expected a new session") }

        guard case .ok = registry.handle(.setEnvironment(sessionID: sessionID, key: "WS_VAR", value: "v")) else {
            return XCTFail("expected set-environment to succeed")
        }
        XCTAssertEqual(registry.environmentStore.resolved(sessionID: sessionID.uuidString)["WS_VAR"], "v")

        guard case .ok = registry.handle(.closeWorkspace(id: wsID)) else {
            return XCTFail("expected close-workspace to succeed")
        }
        XCTAssertNil(
            registry.environmentStore.resolved(sessionID: sessionID.uuidString)["WS_VAR"],
            "closing a workspace must clear every member session's per-session env"
        )
    }

    // MARK: - Orphan-scrollback sweep safety (item 5)

    /// On startup the sweep must keep a `.scroll` file whose surface is referenced by the layout
    /// (even one whose PTY failed to spawn) and delete a `.scroll` whose UUID isn't in the layout.
    func testScrollbackSweepKeepsReferencedDeletesOrphan() throws {
        // Seed a layout that references one surface, plus an unrelated orphan UUID.
        let referencedSurface = UUID()
        let leaf = PaneLeaf(surfaceID: referencedSurface)
        let tab = Tab(rootPane: .leaf(leaf))
        let snapshot = SessionSnapshot(workspaces: [Workspace(sessions: [SessionGroup(tabs: [tab])])])
        try SessionStore().saveImmediately(snapshot)

        // Write a scroll file for the referenced surface AND a genuine orphan.
        let referencedFile = KouenPaths.scrollbackFileURL(forSurfaceID: referencedSurface.uuidString)
        let orphanFile = KouenPaths.scrollbackFileURL(forSurfaceID: UUID().uuidString)
        try Data("history".utf8).write(to: referencedFile)
        try Data("orphan".utf8).write(to: orphanFile)

        // Constructing the registry runs `cleanupOrphanScrollbackFiles` in init.
        let registry = SurfaceRegistry()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: referencedFile.path),
            "a layout-referenced surface's scrollback must survive the startup sweep"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: orphanFile.path),
            "a scrollback file for a UUID absent from the layout is a genuine orphan and must be deleted"
        )

        // The live set must include the layout-referenced surface via the snapshot half of the
        // union — the property that protects a failed-to-spawn surface (in layout, not in sessions).
        XCTAssertTrue(registry.scrollbackLiveSurfaceKeys().contains(referencedSurface.uuidString))
    }
    func test_TS_2302_BE_UT_PromptScanRunsOncePerQuietOutputGeneration() {
        var monitor = SurfaceRegistry.SurfaceMonitor()
        let now = Date(timeIntervalSince1970: 100)
        monitor.lastOutput = now
        monitor.trailingOutput = Data("ordinary output".utf8)
        monitor.outputGeneration = 1
        XCTAssertFalse(monitor.claimPromptScan(now: now.addingTimeInterval(0.3)))
        XCTAssertTrue(monitor.claimPromptScan(now: now.addingTimeInterval(0.5)))
        XCTAssertFalse(monitor.claimPromptScan(now: now.addingTimeInterval(1)))
        monitor.outputGeneration += 1
        monitor.lastOutput = now.addingTimeInterval(1)
        XCTAssertFalse(monitor.claimPromptScan(now: now.addingTimeInterval(1.3)))
        XCTAssertTrue(monitor.claimPromptScan(now: now.addingTimeInterval(1.5)))
    }

    // MARK: - Phase 1.9 Stray Agent Worktree Cleanup

    private func makeTestGitRepo(name: String = "repo") throws -> String {
        let repo = try XCTUnwrap(root).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        runShell("git init -b main && git config user.name 'Test Runner' && git config user.email 'test@example.com' && echo init > init.txt && git add init.txt && git commit -m 'init'", in: repo.path)
        return repo.path
    }

    @discardableResult
    private func runShell(_ command: String, in dir: String) -> Int32 {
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

    private func gitBranchExists(_ branch: String, in repoPath: String) -> Bool {
        runShell("git rev-parse --verify refs/heads/\(branch)", in: repoPath) == 0
    }

    func testCloseTabCleansUpWorktreeAndSafeBranchUnlessShared() throws {
        let repo = try makeTestGitRepo()
        let mgr = WorktreeManager()
        let wtExclusive = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-tab-1", branch: "agent/tab-1", baseRef: "main"))
        let wtShared = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-shared", branch: "agent/shared", baseRef: "main"))

        let registry = SurfaceRegistry()
        defer { registry.stopMonitoring() }

        guard case let .snapshot(initial) = registry.handle(.getSnapshot),
              let wsID = initial.workspaces.first?.id,
              case let .sessionID(sessionID) = registry.handle(.newSession(
                  workspaceID: wsID, cwd: wtExclusive, name: "s", worktreePath: wtExclusive, parentRepoPath: repo
              )),
              case .ok = registry.handle(.selectSession(workspaceID: wsID, sessionID: sessionID)),
              case let .tabID(sharedTab1) = registry.handle(.newTab(workspaceID: wsID, cwd: wtShared)),
              case let .tabID(sharedTab2) = registry.handle(.newTab(workspaceID: wsID, cwd: wtShared)),
              case .ok = registry.handle(.setTabWorktree(tabID: sharedTab1, worktreePath: wtShared, parentRepoPath: repo)),
              case .ok = registry.handle(.setTabWorktree(tabID: sharedTab2, worktreePath: wtShared, parentRepoPath: repo)),
              case let .snapshot(snap) = registry.handle(.getSnapshot),
              let exclusiveTabID = snap.workspaces.flatMap(\.sessions).first(where: { $0.id == sessionID })?.tabs.first?.id
        else { return XCTFail("setup failed") }

        // 1. Closing a tab that shares a worktree with another tab must preserve it.
        let sharedClosed = expectation(description: "closeTab shared")
        XCTAssertTrue(registry.handleOffLock(.closeTab(tabID: sharedTab1)) { resp in
            if case .ok = resp { sharedClosed.fulfill() }
        })
        wait(for: [sharedClosed], timeout: 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtShared))
        XCTAssertTrue(gitBranchExists("agent/shared", in: repo))

        // 2. Closing the exclusive tab removes its worktree and ahead==0 agent/* branch.
        let exclusiveClosed = expectation(description: "closeTab exclusive")
        XCTAssertTrue(registry.handleOffLock(.closeTab(tabID: exclusiveTabID)) { resp in
            if case .ok = resp { exclusiveClosed.fulfill() }
        })
        wait(for: [exclusiveClosed], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtExclusive))
        XCTAssertFalse(gitBranchExists("agent/tab-1", in: repo))

        // 3. Closing the last tab referencing wtShared removes it now.
        let lastSharedClosed = expectation(description: "closeTab last shared")
        XCTAssertTrue(registry.handleOffLock(.closeTab(tabID: sharedTab2)) { resp in
            if case .ok = resp { lastSharedClosed.fulfill() }
        })
        wait(for: [lastSharedClosed], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtShared))
        XCTAssertFalse(gitBranchExists("agent/shared", in: repo))
    }

    func testCloseSessionCleansUpAllTabsWorktreesAndRespectsUnmergedAndDirty() throws {
        let repo = try makeTestGitRepo()
        let mgr = WorktreeManager()
        let wtCleanMerged = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-m", branch: "agent/merged", baseRef: "main"))
        runShell("echo m > m.txt && git add m.txt && git commit -m 'merged'", in: wtCleanMerged)
        XCTAssertTrue(mgr.merge(repoPath: repo, branch: "agent/merged", message: "merge agent/merged"))

        let wtCleanUnmerged = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-u", branch: "agent/unmerged", baseRef: "main"))
        runShell("echo u > u.txt && git add u.txt && git commit -m 'unmerged'", in: wtCleanUnmerged)

        let wtDirty = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-d", branch: "agent/dirty", baseRef: "main"))
        try "dirty".write(toFile: wtDirty + "/dirty.txt", atomically: true, encoding: .utf8)

        let registry = SurfaceRegistry()
        defer { registry.stopMonitoring() }

        guard case let .snapshot(initial) = registry.handle(.getSnapshot),
              let wsID = initial.workspaces.first?.id,
              case let .sessionID(sessionID) = registry.handle(.newSession(
                  workspaceID: wsID, cwd: wtCleanMerged, name: "multi", worktreePath: wtCleanMerged, parentRepoPath: repo
              )),
              case .ok = registry.handle(.selectSession(workspaceID: wsID, sessionID: sessionID)),
              case let .tabID(tab2) = registry.handle(.newTab(workspaceID: wsID, cwd: wtCleanUnmerged)),
              case let .tabID(tab3) = registry.handle(.newTab(workspaceID: wsID, cwd: wtDirty)),
              case .ok = registry.handle(.setTabWorktree(tabID: tab2, worktreePath: wtCleanUnmerged, parentRepoPath: repo)),
              case .ok = registry.handle(.setTabWorktree(tabID: tab3, worktreePath: wtDirty, parentRepoPath: repo))
        else { return XCTFail("setup failed") }

        let closed = expectation(description: "closeSession")
        XCTAssertTrue(registry.handleOffLock(.closeSession(sessionID: sessionID)) { resp in
            if case .ok = resp { closed.fulfill() }
        })
        wait(for: [closed], timeout: 5)

        // Merged clean worktree + branch removed
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtCleanMerged))
        XCTAssertFalse(gitBranchExists("agent/merged", in: repo))

        // Unmerged clean worktree removed, but unmerged agent/* branch preserved
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtCleanUnmerged))
        XCTAssertTrue(gitBranchExists("agent/unmerged", in: repo))

        // Dirty worktree + branch preserved
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtDirty))
        XCTAssertTrue(gitBranchExists("agent/dirty", in: repo))
    }

    func testStartupSweepCleansStrayAgentWorktreesOnly() throws {
        let repo = try makeTestGitRepo()
        let mgr = WorktreeManager()

        let wtActive = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-active", branch: "agent/active", baseRef: "main"))
        let wtStray = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-stray", branch: "agent/stray", baseRef: "main"))
        let wtDirty = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "agent-dirty", branch: "agent/dirty", baseRef: "main"))
        try "dirty".write(toFile: wtDirty + "/uncommitted.txt", atomically: true, encoding: .utf8)
        let wtNonAgent = try XCTUnwrap(mgr.create(repoPath: repo, sessionID: "feature-keep", branch: "feat/keep", baseRef: "main"))

        let activeTab = Tab(cwd: wtActive, worktreePath: wtActive, parentRepoPath: repo)
        let snapshot = SessionSnapshot(workspaces: [Workspace(sessions: [SessionGroup(tabs: [activeTab])])])
        try SessionStore().saveImmediately(snapshot)

        let registry = SurfaceRegistry()
        defer { registry.stopMonitoring() }

        let deadline = Date().addingTimeInterval(5)
        while (FileManager.default.fileExists(atPath: wtStray) || gitBranchExists("agent/stray", in: repo)), Date() < deadline {
            usleep(10_000)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: wtStray), "clean stray agent-* worktree must be swept on startup")
        XCTAssertFalse(gitBranchExists("agent/stray", in: repo), "safe agent/* branch of swept worktree must be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtActive), "active worktree must be preserved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtDirty), "dirty stray agent-* worktree must be preserved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtNonAgent), "non-agent-* worktree must be preserved")
    }

}
