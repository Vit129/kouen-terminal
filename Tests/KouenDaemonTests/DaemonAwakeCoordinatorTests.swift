import Foundation
import XCTest
@testable import KouenDaemonCore
import KouenCore
import KouenIPC
import KouenSettings

private final class MockIdleAssertionHolder: DaemonIdleAssertionHolding, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var isHeld = false

    func setHeld(_ held: Bool, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        isHeld = held
    }
}

private final class MockSleepHelperClient: SleepHelperClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [SleepLeaseRequest] = []
    private var activeLeases: [String: AwakeLeaseSummary] = [:]
    private var unreachable = false

    func setUnreachable(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }; unreachable = value
    }

    func send(_ request: SleepLeaseRequest, timeout: TimeInterval) throws -> SleepLeaseResponse {
        lock.lock()
        defer { lock.unlock() }
        if unreachable { throw CocoaError(.fileNoSuchFile) }
        requests.append(request)
        switch request.action {
        case .acquireOrRenew:
            if let leaseID = request.leaseID {
                activeLeases[leaseID] = AwakeLeaseSummary(
                    ownerKey: request.ownerKey,
                    leaseID: leaseID,
                    reason: request.reason ?? "",
                    expiresAt: Date().addingTimeInterval(60)
                )
            }
        case .release:
            if let leaseID = request.leaseID {
                activeLeases.removeValue(forKey: leaseID)
            }
        case .releaseAllForOwner, .emergencyResetAll:
            activeLeases.removeAll()
        case .status:
            break
        }
        let held = !activeLeases.isEmpty
        return SleepLeaseResponse(
            ok: true,
            desiredSleepDisabled: held,
            kernelSleepDisabled: held,
            thermalCritical: false,
            activeLeases: Array(activeLeases.values)
        )
    }

    func ping(timeout: TimeInterval) -> SleepLeaseResponse? {
        try? send(SleepLeaseRequest(action: .status, ownerKey: "ping"), timeout: timeout)
    }

    var heldCount: Int {
        lock.lock(); defer { lock.unlock() }; return activeLeases.count
    }

    var lastAction: SleepLeaseRequest.Action? {
        lock.lock(); defer { lock.unlock() }; return requests.last?.action
    }
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    var now: TimeInterval = 1_000
    func get() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return now }
    func advance(by delta: TimeInterval) { lock.lock(); defer { lock.unlock() }; now += delta }
}

private final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    var snapshot = SessionSnapshot()
    var surfaceCommands: [String: String] = [:]

    func signals() -> [String] {
        lock.lock()
        let snap = snapshot
        let cmds = surfaceCommands
        lock.unlock()
        return SurfaceRegistry.activeWorkSignals(in: snap, surfaceCommands: cmds)
    }

    func update(snapshot: SessionSnapshot, surfaceCommands: [String: String] = [:]) {
        lock.lock()
        self.snapshot = snapshot
        self.surfaceCommands = surfaceCommands
        lock.unlock()
    }
}

/// Battery, lid and kernel state for the closed-lid battery guard tests.
private final class LaptopBox: @unchecked Sendable {
    private let lock = NSLock()
    private var percent = 95
    private var lidClosed = true
    private var sleepDisabled = false
    private var sleeps = 0
    private var thermalLevel = SystemThermalLevel.nominal

    func set(percent: Int? = nil, lidClosed: Bool? = nil, sleepDisabled: Bool? = nil, thermal: SystemThermalLevel? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let percent { self.percent = percent }
        if let lidClosed { self.lidClosed = lidClosed }
        if let sleepDisabled { self.sleepDisabled = sleepDisabled }
        if let thermal { thermalLevel = thermal }
    }

    var power: PowerSourceSnapshot {
        lock.lock(); defer { lock.unlock() }
        return PowerSourceSnapshot(hasBattery: true, isOnAC: false, batteryPercent: percent)
    }

    var thermal: SystemThermalLevel { lock.lock(); defer { lock.unlock() }; return thermalLevel }
    var isLidClosed: Bool { lock.lock(); defer { lock.unlock() }; return lidClosed }
    var isSleepDisabled: Bool { lock.lock(); defer { lock.unlock() }; return sleepDisabled }
    var sleepCount: Int { lock.lock(); defer { lock.unlock() }; return sleeps }
    func requestSleep() -> Bool { lock.lock(); defer { lock.unlock() }; sleeps += 1; return true }
}

final class DaemonAwakeCoordinatorTests: XCTestCase {
    private func makeBatteryFixture(
        _ laptop: LaptopBox,
        helper: MockSleepHelperClient = MockSleepHelperClient(),
        clock: ClockBox = ClockBox()
    ) -> (DaemonAwakeCoordinator, MockSleepHelperClient) {
        let coordinator = DaemonAwakeCoordinator(
            workSignalsProvider: { ["claude"] },
            safetyMonitor: SystemSafetyMonitor(
                clock: { clock.get() },
                thermalProvider: { laptop.thermal },
                powerProvider: { laptop.power }
            ),
            helperClient: helper,
            assertionHolder: MockIdleAssertionHolder(),
            monotonicNow: { clock.get() },
            settingsProvider: { KouenSettings() },
            kernelSleepReader: { laptop.isSleepDisabled },
            helperInstalledProbe: { .ready },
            closedLidSleepExpected: { laptop.isLidClosed },
            requestSystemSleep: { laptop.requestSleep() },
            ownerKey: "daemon:test"
        )
        return (coordinator, helper)
    }

    func testUnpluggedLaptopStaysAwakeUntilBatteryLimitThenSleepsOnce() {
        let laptop = LaptopBox()
        let (coordinator, helper) = makeBatteryFixture(laptop)

        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 1, "default settings must hold the closed lid on battery")
        laptop.set(percent: 21)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 1)
        XCTAssertEqual(laptop.sleepCount, 0)

        // The kernel does not re-check a lid that is already closed, so the daemon must ask.
        laptop.set(percent: 20)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 0)
        XCTAssertEqual(laptop.sleepCount, 1)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(laptop.sleepCount, 1, "must not keep forcing sleep after it was requested")
    }

    func testHotClosedMacSleepsThenResumesOnFirstWakeWhenCool() {
        let laptop = LaptopBox()
        let clock = ClockBox()
        let (coordinator, helper) = makeBatteryFixture(laptop, clock: clock)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 1)

        laptop.set(thermal: .serious)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 0)
        XCTAssertEqual(laptop.sleepCount, 1)

        // macOS wakes the closed Mac for only a few seconds, so the first check must be enough.
        clock.advance(by: 580)
        laptop.set(thermal: .nominal)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 1)
        XCTAssertEqual(laptop.sleepCount, 1)
    }

    func testBatteryLimitWithLidOpenNeverForcesSleep() {
        let laptop = LaptopBox()
        laptop.set(lidClosed: false)
        let (coordinator, helper) = makeBatteryFixture(laptop)
        coordinator.evaluateWorkSync()
        laptop.set(percent: 20)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 0)
        // Closing the lid later is a real lid event, which macOS handles itself.
        laptop.set(lidClosed: true)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(laptop.sleepCount, 0)
    }

    func testForcedSleepWaitsUntilKernelAllowsSleep() {
        let laptop = LaptopBox()
        let helper = MockSleepHelperClient()
        let (coordinator, _) = makeBatteryFixture(laptop, helper: helper)
        coordinator.evaluateWorkSync()
        helper.setUnreachable(true)
        laptop.set(percent: 20, sleepDisabled: true)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(laptop.sleepCount, 0)

        laptop.set(sleepDisabled: false)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(laptop.sleepCount, 1)
    }

    func testUnchangedTransientHintKeepaliveSkipsRedundantSettingsAndHelperProbes() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func inc() { lock.lock(); value += 1; lock.unlock() }
            func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let clock = ClockBox()
        let settingsReads = Counter()
        let helperProbes = Counter()
        let helper = MockSleepHelperClient()
        let assertions = MockIdleAssertionHolder()
        let safety = SystemSafetyMonitor(
            clock: { clock.get() },
            thermalProvider: { .nominal },
            powerProvider: { .desktopAC }
        )
        let coordinator = DaemonAwakeCoordinator(
            workSignalsProvider: { [] },
            safetyMonitor: safety,
            helperClient: helper,
            assertionHolder: assertions,
            monotonicNow: { clock.get() },
            settingsProvider: { settingsReads.inc(); return KouenSettings() },
            kernelSleepReader: { false },
            helperInstalledProbe: { helperProbes.inc(); return .ready },
            ownerKey: "daemon:test"
        )

        // First active hint evaluates immediately.
        coordinator.setTransientHint(source: "gui-external-ai", active: true, reasons: ["External AI: Claude"])
        XCTAssertEqual(settingsReads.get(), 1)
        XCTAssertEqual(helperProbes.get(), 1)
        XCTAssertTrue(assertions.isHeld)

        // Repeated identical keepalive within heartbeat window only refreshes TTL.
        clock.advance(by: 2)
        coordinator.setTransientHint(source: "gui-external-ai", active: true, reasons: ["External AI: Claude"])
        XCTAssertEqual(settingsReads.get(), 1, "unchanged keepalive hint must not re-read settings from disk")
        XCTAssertEqual(helperProbes.get(), 1, "unchanged keepalive hint must not re-probe sleep helper")

        // Clearing a hint that was not set is a no-op.
        coordinator.setTransientHint(source: "never-set", active: false, reasons: [])
        XCTAssertEqual(settingsReads.get(), 1)

        // Changed reasons evaluate immediately, reusing cached settings within TTL.
        coordinator.setTransientHint(source: "gui-external-ai", active: true, reasons: ["External AI: Codex"])
        XCTAssertEqual(settingsReads.get(), 1, "settings cache stays warm within 5s TTL")

        // Advancing past settings TTL refreshes settings on next evaluation.
        clock.advance(by: 6)
        coordinator.evaluateWorkSync()
        XCTAssertEqual(settingsReads.get(), 2, "settings must reload after TTL expires")

        // reloadSettings() forces immediate settings + helper refresh regardless of TTL.
        _ = coordinator.reloadSettings()
        XCTAssertEqual(settingsReads.get(), 3)
        XCTAssertEqual(helperProbes.get(), 3)
    }

    func testHelperLossDetectedWithinFiveSecondsWhileLeaseHeld() {
        let laptop = LaptopBox()
        let clock = ClockBox()
        let helper = MockSleepHelperClient()
        let (coordinator, _) = makeBatteryFixture(laptop, helper: helper, clock: clock)

        coordinator.evaluateWorkSync()
        XCTAssertEqual(helper.heldCount, 1)

        // Helper becomes unreachable; after 5s while lease is held, coordinator detects it.
        helper.setUnreachable(true)
        clock.advance(by: 5)
        coordinator.evaluateWorkSync()
        let status = coordinator.currentStatus()
        XCTAssertEqual(status.helperState, .installedUnreachable)
        XCTAssertTrue(status.pauseReasons.contains(.helperUnreachable))
    }

    private func makeFixture(
        clock: ClockBox = ClockBox(),
        box: SnapshotBox = SnapshotBox(),
        settings: KouenSettings = KouenSettings()
    ) -> (SnapshotBox, DaemonAwakeCoordinator, MockIdleAssertionHolder, MockSleepHelperClient) {
        let assertions = MockIdleAssertionHolder()
        let helper = MockSleepHelperClient()
        let safety = SystemSafetyMonitor(
            clock: { clock.get() },
            thermalProvider: { .nominal },
            powerProvider: { .desktopAC }
        )
        let coordinator = DaemonAwakeCoordinator(
            workSignalsProvider: { box.signals() },
            safetyMonitor: safety,
            helperClient: helper,
            assertionHolder: assertions,
            monotonicNow: { clock.get() },
            settingsProvider: { settings },
            kernelSleepReader: { false },
            helperInstalledProbe: { .ready },
            ownerKey: "daemon:test"
        )
        return (box, coordinator, assertions, helper)
    }

    func test_TS_2510_BE_IT_activeAgentsPaneAgentsSubagentsHarnessAndSurfaceCommands() {
        let clock = ClockBox()
        let (box, coordinator, assertions, helper) = makeFixture(clock: clock)

        // 1. Split pane: pane 1 idle claude, pane 2 working codex in `paneAgents`, plus per-surface `swift build`
        let s1 = SurfaceID()
        let s2 = SurfaceID()
        let rootPane = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .leaf(PaneLeaf(surfaceID: s1)),
            second: .leaf(PaneLeaf(surfaceID: s2))
        )
        let idleClaude = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 111, activity: .idle)
        let workingCodex = AgentSnapshot(kind: .codex, executable: "codex", pid: 222, activity: .working)
        let tab = Tab(
            title: "Split",
            rootPane: rootPane,
            agent: idleClaude,
            paneAgents: [s1.uuidString: idleClaude, s2.uuidString: workingCodex],
            currentCommand: "zsh" // tab-level overwritten by idle pane; per-surface map catches s1
        )
        let wsID = UUID()
        let sessID = UUID()
        box.update(
            snapshot: SessionSnapshot(workspaces: [
                Workspace(id: wsID, name: "W", sessions: [SessionGroup(id: sessID, name: "S", tabs: [tab])])
            ]),
            surfaceCommands: [s1.uuidString: "swift build", s2.uuidString: "zsh"]
        )

        coordinator.evaluateWorkSync()
        XCTAssertTrue(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 1)
        let reasons = coordinator.currentStatus().activeReasons
        XCTAssertTrue(reasons.contains("Codex working"))
        XCTAssertTrue(reasons.contains("swift build"))

        // 2. When Codex becomes idle and s1 returns to zsh, release after 5s debounce
        let idleTab = Tab(
            id: tab.id,
            title: "Split",
            rootPane: rootPane,
            agent: idleClaude,
            paneAgents: [s1.uuidString: idleClaude, s2.uuidString: AgentSnapshot(kind: .codex, executable: "codex", pid: 222, activity: .idle)],
            currentCommand: "zsh"
        )
        box.update(
            snapshot: SessionSnapshot(workspaces: [
                Workspace(id: wsID, name: "W", sessions: [SessionGroup(id: sessID, name: "S", tabs: [idleTab])])
            ]),
            surfaceCommands: [s1.uuidString: "zsh", s2.uuidString: "zsh"]
        )
        coordinator.evaluateWorkSync()
        clock.advance(by: 6)
        coordinator.evaluateWorkSync()
        XCTAssertFalse(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 0)

        // 3. Working subagent holds awake; idle awaiting agent alone does not
        let subTab = Tab(
            id: tab.id,
            title: "Sub",
            rootPane: rootPane,
            subagents: [AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 333, activity: .working)],
            currentCommand: "fish"
        )
        box.update(
            snapshot: SessionSnapshot(workspaces: [
                Workspace(id: wsID, name: "W", sessions: [SessionGroup(id: sessID, name: "S", tabs: [subTab])])
            ]),
            surfaceCommands: [:]
        )
        coordinator.evaluateWorkSync()
        XCTAssertTrue(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 1)

        // 4. Clear subagent -> idle, then verify ClaudeCodeHarness running summary triggers awake
        let awaitingTab = Tab(
            id: tab.id,
            title: "Idle",
            rootPane: rootPane,
            agent: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 111, activity: .awaiting),
            currentCommand: "zsh"
        )
        box.update(
            snapshot: SessionSnapshot(workspaces: [
                Workspace(id: wsID, name: "W", sessions: [SessionGroup(id: sessID, name: "S", tabs: [awaitingTab])])
            ]),
            surfaceCommands: [:]
        )
        clock.advance(by: 6)
        coordinator.evaluateWorkSync()
        XCTAssertFalse(assertions.isHeld)

        coordinator.updateHarnessRuns([
            ClaudeCodeHarness.RunSummary(id: UUID(), state: .running, cwd: "/tmp/proj", startedAt: Date())
        ])
        coordinator.evaluateWorkSync()
        XCTAssertTrue(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 1)
    }

    func test_TS_2511_BE_IT_trailingDebounceOscHintTTLAndGuiDisconnectCleanup() {
        let clock = ClockBox()
        let (_, coordinator, assertions, helper) = makeFixture(clock: clock)

        // OSC 9;4 transient hint holds idle + closed-lid
        coordinator.setTransientHint(source: "osc-progress", active: true, reasons: ["OSC Progress"], ttlSeconds: 20)
        XCTAssertTrue(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 1)

        // Clear via explicit hint off -> stays held during 5s debounce, releases at >= 5s
        coordinator.setTransientHint(source: "osc-progress", active: false, reasons: [])
        clock.advance(by: 4.0)
        coordinator.evaluateWorkSync()
        XCTAssertTrue(assertions.isHeld, "Must stay held during 5s debounce window")

        clock.advance(by: 1.5)
        coordinator.evaluateWorkSync()
        XCTAssertFalse(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 0)

        // Re-arm 20s TTL -> expires at 20s even if GUI crashed without clearing
        coordinator.setTransientHint(source: "osc-progress:2", active: true, reasons: ["Crash test"], ttlSeconds: 20)
        XCTAssertTrue(assertions.isHeld)
        clock.advance(by: 20.1)
        coordinator.evaluateWorkSync()
        clock.advance(by: 5.1)
        coordinator.evaluateWorkSync()
        XCTAssertFalse(assertions.isHeld)

        // GUI disconnect immediately clears `osc-progress*` and `gui-*` hints
        coordinator.setTransientHint(source: "osc-progress:3", active: true, reasons: ["GUI disconnect"], ttlSeconds: 20)
        coordinator.setTransientHint(source: "gui-progress", active: true, reasons: ["GUI OSC 9;4"], ttlSeconds: 20)
        XCTAssertTrue(assertions.isHeld)
        coordinator.clearTransientHints(forSourcePrefix: "osc-progress")
        coordinator.clearTransientHints(forSourcePrefix: "gui-")
        clock.advance(by: 5.1)
        coordinator.evaluateWorkSync()
        XCTAssertFalse(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 0)
    }

    func test_TS_2512_BE_IT_manualTimerAndGracefulDaemonShutdownRelease() {
        let clock = ClockBox()
        let (_, coordinator, assertions, helper) = makeFixture(clock: clock)

        let snap = coordinator.setManualAwake(.forDuration(seconds: 900))
        XCTAssertTrue(snap.idleSleepHeld)
        XCTAssertTrue(snap.closedLidLeaseHeld)
        XCTAssertEqual(snap.manualRemainingSeconds, 900)

        clock.advance(by: 899)
        let almost = coordinator.currentStatus()
        XCTAssertTrue(almost.idleSleepHeld)
        XCTAssertEqual(almost.manualRemainingSeconds, 1)

        clock.advance(by: 1.1)
        let expired = coordinator.currentStatus()
        XCTAssertFalse(expired.idleSleepHeld)
        XCTAssertEqual(expired.manualMode, .off)
        XCTAssertEqual(helper.heldCount, 0)

        // Indefinite manual mode released synchronously on daemon stop()
        _ = coordinator.setManualAwake(.indefinitely)
        XCTAssertTrue(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 1)

        coordinator.stop()
        XCTAssertFalse(assertions.isHeld)
        XCTAssertEqual(helper.heldCount, 0)
        XCTAssertEqual(helper.lastAction, .releaseAllForOwner)
    }

    /// Evaluations between helper probes have no fresh helper response; they must keep reporting the
    /// last known leases instead of an empty list, which reads as kernel drift.
    func testLeasesFromAnotherOwnerSurviveEvaluationsBetweenProbes() throws {
        let clock = ClockBox()
        let helper = MockSleepHelperClient()
        _ = try helper.send(
            SleepLeaseRequest(action: .acquireOrRenew, ownerKey: "other", leaseID: "other-lease", reason: "other"),
            timeout: 1
        )
        let coordinator = DaemonAwakeCoordinator(
            workSignalsProvider: { [] },
            helperClient: helper,
            assertionHolder: MockIdleAssertionHolder(),
            monotonicNow: { clock.get() },
            settingsProvider: { KouenSettings() },
            kernelSleepReader: { true },
            helperInstalledProbe: { .ready },
            closedLidSleepExpected: { false },
            requestSystemSleep: { false }
        )
        let probed = coordinator.reloadSettings()
        XCTAssertEqual(probed.activeLeases.count, 1)
        XCTAssertFalse(probed.hasKernelDrift)

        clock.advance(by: 1)
        let between = coordinator.currentStatus()
        XCTAssertEqual(between.activeLeases.count, 1)
        XCTAssertFalse(between.hasKernelDrift)
    }
}
