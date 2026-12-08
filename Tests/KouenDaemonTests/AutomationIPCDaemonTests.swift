import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

/// Integration tests for Automation IPC (P41) via SurfaceRegistry.handle() directly,
/// same pattern as TaskIPCDaemonTests — no socket, real KOUEN_HOME sandbox.
final class AutomationIPCDaemonTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-automation-daemon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateListGetUpdatePauseResumeDeleteRoundTripViaIPC() throws {
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "ทำต่อ p40", intervalMinutes: 60
        )) else {
            return XCTFail("Expected .automationInfo from automationCreate")
        }
        XCTAssertEqual(created.prompt, "ทำต่อ p40")
        XCTAssertTrue(created.enabled)

        guard case let .automations(list) = registry.handle(.automationList) else {
            return XCTFail("Expected .automations from automationList")
        }
        XCTAssertEqual(list.count, 1)

        guard case let .automationInfo(fetched?) = registry.handle(.automationGet(id: created.id)) else {
            return XCTFail("Expected .automationInfo from automationGet")
        }
        XCTAssertEqual(fetched.id, created.id)

        guard case let .automationInfo(updated?) = registry.handle(.automationUpdate(
            id: created.id, repoPath: nil, agent: nil, prompt: "ทำต่อ p41", intervalMinutes: nil
        )) else {
            return XCTFail("Expected .automationInfo from automationUpdate")
        }
        XCTAssertEqual(updated.prompt, "ทำต่อ p41")

        guard case let .automationInfo(paused?) = registry.handle(.automationSetEnabled(id: created.id, enabled: false)) else {
            return XCTFail("Expected .automationInfo from pause")
        }
        XCTAssertFalse(paused.enabled)

        guard case let .automationInfo(resumed?) = registry.handle(.automationSetEnabled(id: created.id, enabled: true)) else {
            return XCTFail("Expected .automationInfo from resume")
        }
        XCTAssertTrue(resumed.enabled)

        guard case .ok = registry.handle(.automationDelete(id: created.id)) else {
            return XCTFail("Expected .ok from automationDelete")
        }
        guard case let .automationInfo(gone) = registry.handle(.automationGet(id: created.id)) else {
            return XCTFail("Expected .automationInfo from automationGet after delete")
        }
        XCTAssertNil(gone)
    }

    func testUpdateAndDeleteOnMissingIDReturnsError() {
        let registry = SurfaceRegistry()
        guard case .error = registry.handle(.automationUpdate(
            id: UUID(), repoPath: nil, agent: nil, prompt: "nope", intervalMinutes: nil
        )) else {
            return XCTFail("Expected .error from automationUpdate on missing id")
        }
        guard case .error = registry.handle(.automationDelete(id: UUID())) else {
            return XCTFail("Expected .error from automationDelete on missing id")
        }
    }

    func testRunNowSpawnsSessionAndRecordsRun() throws {
        let registry = SurfaceRegistry()
        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "hello", intervalMinutes: 0
        )) else {
            return XCTFail("Expected .automationInfo from automationCreate")
        }

        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected .ok from automationRunNow")
        }

        guard case let .automationInfo(fired?) = registry.handle(.automationGet(id: created.id)) else {
            return XCTFail("Expected .automationInfo from automationGet after runNow")
        }
        XCTAssertEqual(fired.lastRunStatus, "ok")
        XCTAssertNotNil(fired.lastRunAt)

        guard case let .surfaces(surfaces) = registry.handle(.listSurfaces) else {
            return XCTFail("Expected .surfaces from listSurfaces")
        }
        XCTAssertTrue(surfaces.count >= 1, "runNow should have spawned at least one surface")
    }

    func testRunNowOnMissingIDReturnsError() {
        let registry = SurfaceRegistry()
        guard case .error = registry.handle(.automationRunNow(id: UUID())) else {
            return XCTFail("Expected .error from automationRunNow on missing id")
        }
    }

    func testCreateWithScheduleAndOptionsAndValidation() throws {
        let registry = SurfaceRegistry()

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "daily", intervalMinutes: 0,
            schedule: .daily(hour: 9, minute: 0),
            options: AutomationOptions(precheckCommand: "true", precheckTimeoutSeconds: 30, model: "claude-opus-4-5", effort: "high")
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        XCTAssertEqual(created.schedule, .daily(hour: 9, minute: 0))
        XCTAssertEqual(created.precheckCommand, "true")
        XCTAssertEqual(created.precheckTimeoutSeconds, 30)
        XCTAssertEqual(created.model, "claude-opus-4-5")
        XCTAssertEqual(created.effort, "high")
        XCTAssertNotNil(created.nextRunAt)

        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bad cron", intervalMinutes: 0,
            schedule: .cron("bad")
        )) else {
            return XCTFail("Expected .error for bad cron")
        }

        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bad model", intervalMinutes: 0,
            options: AutomationOptions(model: "a b; rm")
        )) else {
            return XCTFail("Expected .error for invalid model")
        }

        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bad effort", intervalMinutes: 0,
            options: AutomationOptions(effort: "low; rm -rf")
        )) else {
            return XCTFail("Expected .error for invalid effort")
        }

        guard case let .automationInfo(legacy?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "legacy", intervalMinutes: 15
        )) else {
            return XCTFail("Expected .automationInfo for legacy create")
        }
        XCTAssertEqual(legacy.schedule?.kind, .interval)
    }

    func testPrecheckSkipAndTimeoutAndRunNowBypass() throws {
        let registry = SurfaceRegistry()

        // 1. Precheck skip (exit 1)
        guard case let .automationInfo(skipJob?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "skip", intervalMinutes: 1,
            options: AutomationOptions(precheckCommand: "exit 1")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        let beforeSurfaces: Int
        if case let .surfaces(s) = registry.handle(.listSurfaces) {
            beforeSurfaces = s.count
        } else {
            return XCTFail("Expected .surfaces")
        }

        registry.tickAutomations()
        let skipStatus = waitForStatus(registry: registry, id: skipJob.id, prefix: "skipped", timeout: 5.0)
        XCTAssertEqual(skipStatus, "skipped: precheck exit 1")

        if case let .surfaces(afterSurfaces) = registry.handle(.listSurfaces) {
            XCTAssertEqual(afterSurfaces.count, beforeSurfaces, "Skipped precheck must not spawn a session")
        }

        // 2. Precheck timeout (sleep 5 with timeout 1)
        guard case let .automationInfo(timeoutJob?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "timeout", intervalMinutes: 1,
            options: AutomationOptions(precheckCommand: "sleep 5", precheckTimeoutSeconds: 1)
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        registry.tickAutomations()
        let timeoutStatus = waitForStatus(registry: registry, id: timeoutJob.id, prefix: "skipped", timeout: 5.0)
        XCTAssertEqual(timeoutStatus, "skipped: precheck timed out")

        // 3. Run now bypasses precheck (exit 1 and sleep 5)
        guard case let .automationInfo(manualFail?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bypass1", intervalMinutes: 0,
            schedule: .manual, options: AutomationOptions(precheckCommand: "exit 1")
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        guard case let .automationInfo(manualSlow?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bypass2", intervalMinutes: 0,
            schedule: .manual, options: AutomationOptions(precheckCommand: "sleep 5", precheckTimeoutSeconds: 1)
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        let start = Date()
        guard case .ok = registry.handle(.automationRunNow(id: manualFail.id)),
              case .ok = registry.handle(.automationRunNow(id: manualSlow.id)) else {
            return XCTFail("Expected .ok from automationRunNow")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)

        if case let .automationInfo(info1?) = registry.handle(.automationGet(id: manualFail.id)) {
            XCTAssertEqual(info1.lastRunStatus, "ok")
            XCTAssertFalse(info1.lastRunStatus?.hasPrefix("skipped") ?? false)
        } else {
            XCTFail("Expected automationGet for manualFail")
        }
        if case let .automationInfo(info2?) = registry.handle(.automationGet(id: manualSlow.id)) {
            XCTAssertEqual(info2.lastRunStatus, "ok")
            XCTAssertFalse(info2.lastRunStatus?.hasPrefix("skipped") ?? false)
        } else {
            XCTFail("Expected automationGet for manualSlow")
        }
    }

    private func waitForStatus(registry: SurfaceRegistry, id: UUID, prefix: String, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case let .automationInfo(info?) = registry.handle(.automationGet(id: id)),
               let status = info.lastRunStatus,
               status.hasPrefix(prefix) {
                return status
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    func testGraceWindowValidationAndDefaultAndTickSkip() throws {
        let registry = SurfaceRegistry()

        // 1. Explicit graceSeconds
        guard case let .automationInfo(explicit?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "explicit", intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        XCTAssertEqual(explicit.graceSeconds, 3600)

        // 2. Invalid graceSeconds
        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "neg", intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: -5)
        )) else {
            return XCTFail("Expected .error for negative graceSeconds")
        }
        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "tooSmall", intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 1)
        )) else {
            return XCTFail("Expected .error for graceSeconds == 1")
        }

        // 3. Default 12h when options omitted
        guard case let .automationInfo(defaulted?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "defaulted", intervalMinutes: 60
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        XCTAssertEqual(defaulted.graceSeconds, 43_200)
        _ = registry.handle(.automationDelete(id: defaulted.id))

        // 4. Missed via tick: slot is now (firstFire), tick at +7200 > 3600 => skipped, no session spawned
        let beforeSurfaces: Int
        if case let .surfaces(s) = registry.handle(.listSurfaces) {
            beforeSurfaces = s.count
        } else {
            return XCTFail("Expected .surfaces")
        }
        registry.tickAutomations(now: Date().addingTimeInterval(7200))
        if case let .automationInfo(afterMiss?) = registry.handle(.automationGet(id: explicit.id)) {
            XCTAssertTrue(afterMiss.lastRunStatus?.hasPrefix("missed:") ?? false)
        } else {
            return XCTFail("Expected automationGet after miss")
        }
        if case let .surfaces(afterSurfaces) = registry.handle(.listSurfaces) {
            XCTAssertEqual(afterSurfaces.count, beforeSurfaces, "Missed job must not spawn a session")
        }

        // 5. Run now on a job whose slot is 10 days old still fires ("ok")
        guard case let .automationInfo(oldJob?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "old-run-now", intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        registry.tickAutomations(now: Date().addingTimeInterval(10 * 86_400))
        guard case .ok = registry.handle(.automationRunNow(id: oldJob.id)) else {
            return XCTFail("Expected .ok from automationRunNow")
        }
        if case let .automationInfo(ranNow?) = registry.handle(.automationGet(id: oldJob.id)) {
            XCTAssertEqual(ranNow.lastRunStatus, "ok")
        } else {
            return XCTFail("Expected automationGet after runNow")
        }

        // 6. Fresh job within grace fires ("ok")
        guard case let .automationInfo(fresh?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "fresh", intervalMinutes: 60,
            options: AutomationOptions(graceSeconds: 3600)
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        registry.tickAutomations(now: Date().addingTimeInterval(60))
        if case let .automationInfo(ranFresh?) = registry.handle(.automationGet(id: fresh.id)) {
            XCTAssertEqual(ranFresh.lastRunStatus, "ok")
        } else {
            return XCTFail("Expected automationGet after fresh tick")
        }
    }

    func testSessionReuseValidationAndSummary() throws {
        let registry = SurfaceRegistry()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"),
            withIntermediateDirectories: true
        )

        // 1. Invalid sessionMode
        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "bad mode", intervalMinutes: 0,
            options: AutomationOptions(sessionMode: "forever")
        )) else {
            return XCTFail("Expected .error for invalid sessionMode")
        }

        // 2. Reuse + worktree create => error
        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "wt+reuse", intervalMinutes: 0,
            options: AutomationOptions(workspaceMode: "worktree", sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .error for reuse + worktree create")
        }

        // 3. Reuse with codex => error
        guard case .error = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "codex", prompt: "codex+reuse", intervalMinutes: 0,
            options: AutomationOptions(sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .error for reuse with codex")
        }

        // 3b. Reuse with auto-routed agent => error
        guard case let .error(autoErr) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "auto", prompt: "auto+reuse", intervalMinutes: 0,
            options: AutomationOptions(sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .error for reuse with auto agent")
        }
        XCTAssertTrue(autoErr.contains("specific agent"))

        // 4. Update an existing worktree job to reuse => error
        guard case let .automationInfo(wtJob?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "wt", intervalMinutes: 0,
            options: AutomationOptions(workspaceMode: "worktree")
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        guard case .error = registry.handle(.automationUpdate(
            id: wtJob.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .error updating worktree job to reuse")
        }

        // 5. Reuse with claude => ok and summary shows sessionMode == "reuse"
        guard case let .automationInfo(reuseJob?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "reuse ok", intervalMinutes: 0,
            options: AutomationOptions(sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .automationInfo for claude reuse")
        }
        XCTAssertEqual(reuseJob.sessionMode, "reuse")
        XCTAssertNil(reuseJob.lastSessionID)

        // 6. Update an existing reuse job to worktree => error
        guard case .error = registry.handle(.automationUpdate(
            id: reuseJob.id, repoPath: nil, agent: nil, prompt: nil, intervalMinutes: nil,
            options: AutomationOptions(workspaceMode: "worktree")
        )) else {
            return XCTFail("Expected .error updating reuse job to worktree")
        }
    }

    func testReuseClaudeFirePinsSessionIDAndFallsBackWhenTranscriptMissing() throws {
        let registry = SurfaceRegistry()
        guard case let .automationInfo(job?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "reuse run", intervalMinutes: 0,
            schedule: .manual, options: AutomationOptions(sessionMode: "reuse")
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        // First run: no previous session => fresh fallback, pins a valid lowercase UUID
        guard case .ok = registry.handle(.automationRunNow(id: job.id)) else {
            return XCTFail("Expected .ok on first run")
        }
        guard case let .automationInfo(afterFirst?) = registry.handle(.automationGet(id: job.id)) else {
            return XCTFail("Expected .automationInfo after first run")
        }
        XCTAssertEqual(afterFirst.lastRunStatus, "ok (fresh: no previous session)")
        let firstID = try XCTUnwrap(afterFirst.lastSessionID)
        XCTAssertEqual(firstID, firstID.lowercased())
        XCTAssertNotNil(UUID(uuidString: firstID))

        // Close the first run's session so the overlap guard treats it as finished before the second run.
        if case let .snapshot(snap) = registry.handle(.getSnapshot),
           let firstSession = snap.workspaces.flatMap(\.sessions).first(where: { $0.name == "Automation" }) {
            _ = registry.handle(.closeSession(sessionID: firstSession.id))
        }

        // Second run: transcript file does not exist on disk => fresh fallback ("previous session not found"), new pin
        guard case .ok = registry.handle(.automationRunNow(id: job.id)) else {
            return XCTFail("Expected .ok on second run")
        }
        guard case let .automationInfo(afterSecond?) = registry.handle(.automationGet(id: job.id)) else {
            return XCTFail("Expected .automationInfo after second run")
        }
        XCTAssertEqual(afterSecond.lastRunStatus, "ok (fresh: previous session not found)")
        let secondID = try XCTUnwrap(afterSecond.lastSessionID)
        XCTAssertEqual(secondID, secondID.lowercased())
        XCTAssertNotNil(UUID(uuidString: secondID))
        XCTAssertNotEqual(secondID, firstID)
    }
}
