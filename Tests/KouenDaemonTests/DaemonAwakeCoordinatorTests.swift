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

    func send(_ request: SleepLeaseRequest, timeout: TimeInterval) throws -> SleepLeaseResponse {
        lock.lock()
        defer { lock.unlock() }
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

final class DaemonAwakeCoordinatorTests: XCTestCase {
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
}
