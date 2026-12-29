import XCTest
@testable import KouenCore
@testable import KouenDaemonCore

final class AutomationLockRecoveryTests: XCTestCase {
    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ initial: Date) { self.current = initial }
        var now: Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(by seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    }

    private var root: URL!
    private var previousHome: String?
    private var previousUserHome: String?
    private var previousPath: String?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        previousUserHome = getenv("HOME").map { String(cString: $0) }
        previousPath = getenv("PATH").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-auto-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fakeBin = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        // Stub `claude` so login shells never launch a real CLI agent (macOS /etc/profile resets PATH).
        let stub = fakeBin.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let profile = "export PATH=\"\(fakeBin.path):/usr/bin:/bin\"\n"
        try Data(profile.utf8).write(to: dir.appendingPathComponent(".profile"))
        try Data(profile.utf8).write(to: dir.appendingPathComponent(".bash_profile"))
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        setenv("HOME", dir.path, 1)
        setenv("PATH", "\(fakeBin.path):/usr/bin:/bin", 1)
        try KouenPaths.ensureDirectories()
        var settings = KouenSettings.load()
        settings.defaultShell = "/bin/sh"
        try settings.save()
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        if let previousUserHome { setenv("HOME", previousUserHome, 1) } else { unsetenv("HOME") }
        if let previousPath { setenv("PATH", previousPath, 1) } else { unsetenv("PATH") }
        try? FileManager.default.removeItem(at: root)
    }

    private func waitForPromptDelivered(registry: SurfaceRegistry, id: UUID, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if registry.isAutomationPromptDelivered(id) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func test_unseenAgentReleasesLockAfterGraceWhenShellInForeground() throws {
        let clock = MutableClock(Date())
        let registry = SurfaceRegistry(
            agentScan: { [:] },
            automationPromptDelay: 0.05,
            clock: { clock.now }
        )
        defer { registry.stopMonitoring() }

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "echo done", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }

        // First run succeeds and starts the shell (agent binary is absent under PATH=/usr/bin:/bin).
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected initial automationRunNow to succeed")
        }
        XCTAssertTrue(waitForPromptDelivered(registry: registry, id: created.id), "Prompt should be delivered")
        // Give the shell a moment to finish `echo done` and reclaim the foreground.
        Thread.sleep(forTimeInterval: 0.25)

        // Direction 1 (within grace, < 45s): even with shell in foreground and no agent detected yet,
        // hold the lock so a slow-starting agent waiting on the 30s idle scanner cannot overlap.
        clock.advance(by: 30)
        if case .error = registry.handle(.automationRunNow(id: created.id)) {
            // Expected
        } else {
            XCTFail("Expected automationRunNow to stay locked within startup grace (+30s)")
        }

        // Direction 2 (past grace, >= 45s): shell owns the foreground and no agent was ever seen — release.
        clock.advance(by: 16)
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected automationRunNow to release lock after startup grace (+46s)")
        }
        guard case let .automationInfo(after?) = registry.handle(.automationGet(id: created.id)) else {
            return XCTFail("Expected automationGet after second run")
        }
        XCTAssertEqual(after.lastRunStatus, "ok")
    }

    func test_unseenForegroundProcessStillHoldsLockPastStartupGrace() throws {
        let clock = MutableClock(Date())
        let registry = SurfaceRegistry(
            agentScan: { [:] },
            automationPromptDelay: 0.05,
            clock: { clock.now }
        )
        defer { registry.stopMonitoring() }

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "sleep 3", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected initial automationRunNow to succeed")
        }
        XCTAssertTrue(waitForPromptDelivered(registry: registry, id: created.id), "Prompt should be delivered")
        // Give the shell a moment to launch `sleep 3` so a foreground child owns the PTY.
        Thread.sleep(forTimeInterval: 0.25)

        // Past the 45s startup grace, `sleep 3` is still in the foreground (simulating a healthy
        // agent the scanner has not seen yet): the lock MUST stay held.
        clock.advance(by: 60)
        if case .error = registry.handle(.automationRunNow(id: created.id)) {
            // Expected
        } else {
            XCTFail("Must not overlap while a foreground process is still running on the automation pane")
        }

        // Wait for `sleep 3` to finish and the shell to reclaim the foreground, then confirm release.
        Thread.sleep(forTimeInterval: 3.3)
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected lock to release once foreground process exited past startup grace")
        }
    }

    func test_tickAutomationsReleasesLockAfterGrace() throws {
        let base = Date()
        let clock = MutableClock(base)
        let registry = SurfaceRegistry(
            agentScan: { [:] },
            automationPromptDelay: 0.05,
            clock: { clock.now }
        )
        defer { registry.stopMonitoring() }

        guard case let .automationInfo(created?) = registry.handle(.automationCreate(
            repoPath: root.path, workspaceID: nil, agent: "claude", prompt: "echo done", intervalMinutes: 1
        )) else {
            return XCTFail("Expected .automationInfo")
        }
        guard case .ok = registry.handle(.automationRunNow(id: created.id)) else {
            return XCTFail("Expected initial automationRunNow to succeed")
        }
        XCTAssertTrue(waitForPromptDelivered(registry: registry, id: created.id))
        Thread.sleep(forTimeInterval: 0.25)

        // At +120s (well past grace), tickAutomations must fire instead of skipping forever.
        registry.tickAutomations(now: base.addingTimeInterval(120))
        guard case let .automationInfo(after?) = registry.handle(.automationGet(id: created.id)) else {
            return XCTFail("Expected automationGet after tick")
        }
        XCTAssertEqual(after.lastRunStatus, "ok", "Automation stayed wedged as: \(after.lastRunStatus ?? "nil")")
    }
}
