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
            options: AutomationOptions(effort: "turbo")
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
}
