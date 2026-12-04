import XCTest
@testable import KouenCore
@testable import KouenDaemonCore
@testable import KouenIPC

final class DaemonAgentRecoveryTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?
    private var registry: SurfaceRegistry?

    override func setUpWithError() throws {
        previousHome = getenv("KOUEN_HOME").map { String(cString: $0) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = dir
        setenv("KOUEN_HOME", dir.path, 1)
        try KouenPaths.ensureDirectories()
    }

    override func tearDownWithError() throws {
        if let registry {
            registry.stopMonitoring()
            if case let .snapshot(snap) = registry.handle(.getSnapshot) {
                for ws in snap.workspaces {
                    _ = registry.handle(.closeWorkspace(id: ws.id))
                }
            }
            self.registry = nil
        }
        if let previousHome { setenv("KOUEN_HOME", previousHome, 1) } else { unsetenv("KOUEN_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    func testDaemonRestartResumesWorkingAndIdleAgentsWithSessionIDsAndClearsRecoveredOnLiveUpdate() throws {
        let workingID = UUID()
        let idleWithID = UUID()
        let workingMissingID = UUID()
        let idleMissingID = UUID()
        let cappedID = UUID()

        let now = Date()
        let surfaces = [
            PaneSurface(
                id: workingID,
                title: "Working",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: "sess-working",
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .exited,
                    lastUpdatedAt: now
                )
            ),
            PaneSurface(
                id: idleWithID,
                title: "IdleWithID",
                recovery: PaneRecoveryInfo(
                    agentKind: .codex,
                    agentSessionID: "sess-idle",
                    cwd: root.path,
                    preCrashActivity: .idle,
                    state: .exited,
                    lastUpdatedAt: now
                )
            ),
            PaneSurface(
                id: workingMissingID,
                title: "WorkingNoID",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: nil,
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .exited,
                    lastUpdatedAt: now
                )
            ),
            PaneSurface(
                id: idleMissingID,
                title: "IdleNoID",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: nil,
                    cwd: root.path,
                    preCrashActivity: .idle,
                    state: .exited,
                    lastUpdatedAt: now
                )
            ),
            PaneSurface(
                id: cappedID,
                title: "Capped",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: "sess-capped",
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .exited,
                    lastUpdatedAt: now.addingTimeInterval(-120),
                    lastRespawnAttemptAt: now.addingTimeInterval(-120),
                    attemptCount: AgentRecoveryPolicy.maxAutoAttempts
                )
            ),
        ]

        let leaf = PaneLeaf(id: UUID(), surfaceID: workingID, surfaces: surfaces, activeSurfaceID: workingID)
        let tab = Tab(id: UUID(), title: "Recovery", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        let persisted = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)

        let store = SessionStore()
        try store.saveImmediately(persisted)

        let freshRegistry = SurfaceRegistry(enableVersionBanner: false)
        self.registry = freshRegistry

        guard case let .snapshot(restored) = freshRegistry.handle(.getSnapshot) else {
            return XCTFail("Expected .snapshot from restored SurfaceRegistry")
        }
        guard let restoredTab = restored.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected restored tab")
        }

        let restoredSurfaces = Dictionary(
            restoredTab.rootPane.allLeaves().flatMap(\.surfaces).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for id in [workingID, idleWithID, workingMissingID, idleMissingID, cappedID] {
            let pid = restoredSurfaces[id]?.pid ?? 0
            XCTAssertGreaterThan(pid, 0, "Restored surface \(id) must carry a live child PID")
        }

        let workingRec = restoredSurfaces[workingID]?.recovery
        XCTAssertEqual(workingRec?.state, .recovered)
        XCTAssertEqual(workingRec?.attemptCount, 1)
        XCTAssertNotNil(workingRec?.lastRespawnAttemptAt)

        let idleRec = restoredSurfaces[idleWithID]?.recovery
        XCTAssertEqual(idleRec?.state, .recovered)
        XCTAssertEqual(idleRec?.attemptCount, 1)
        XCTAssertNotNil(idleRec?.lastRespawnAttemptAt)

        let missingRec = restoredSurfaces[workingMissingID]?.recovery
        XCTAssertEqual(missingRec?.state, .unresolved)
        XCTAssertEqual(missingRec?.attemptCount, 0)

        let idleMissingRec = restoredSurfaces[idleMissingID]?.recovery
        XCTAssertEqual(idleMissingRec?.state, .exited)
        XCTAssertEqual(idleMissingRec?.attemptCount, 0)

        let cappedRec = restoredSurfaces[cappedID]?.recovery
        XCTAssertEqual(cappedRec?.state, .retryable)
        XCTAssertEqual(cappedRec?.attemptCount, AgentRecoveryPolicy.maxAutoAttempts)

        // Live agent detection clears any stale recovery state to .exited (never .recovered)
        freshRegistry.applyAgentChanges([
            idleMissingID.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4242, activity: .working),
                subagents: []
            ),
            cappedID.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4243, activity: .working),
                subagents: []
            ),
        ])

        guard case let .snapshot(afterLive) = freshRegistry.handle(.getSnapshot),
              let liveTab = afterLive.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected snapshot after applyAgentChanges")
        }
        XCTAssertEqual(liveTab.rootPane.surfaceRecovery(idleMissingID)?.state, .exited)
        XCTAssertEqual(liveTab.rootPane.surfaceRecovery(cappedID)?.state, .exited)
    }

    func testClaudeSessionLocatorExtractsSessionID() throws {
        let sessionsDir = root.appendingPathComponent("claude-sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let pid: Int32 = 42424
        let json = #"{"pid":42424,"sessionId":"claude-sess-xyz","cwd":"/tmp"}"#
        try json.write(to: sessionsDir.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)

        XCTAssertEqual(
            ClaudeSessionLocator.sessionID(pid: pid, sessionsDir: sessionsDir),
            "claude-sess-xyz"
        )
    }

    func testApplyAgentChangesPopulatesAgentSessionID() throws {
        let surfaceID = UUID()
        let leaf = PaneLeaf(id: UUID(), surfaceID: surfaceID, surfaces: [PaneSurface(id: surfaceID, title: "Shell")], activeSurfaceID: surfaceID)
        let tab = Tab(id: UUID(), title: "Capture", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionIDResolver: { kind, pid, _ in
                switch kind {
                case .claudeCode: return "claude-sid-\(pid)"
                case .antigravity: return "agy-sid-\(pid)"
                default: return nil
                }
            }
        )
        self.registry = reg

        reg.applyAgentChanges([
            surfaceID.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 1001, activity: .working),
                subagents: []
            ),
        ])

        guard case let .snapshot(afterClaude) = reg.handle(.getSnapshot),
              let claudeTab = afterClaude.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected snapshot after claude applyAgentChanges")
        }
        XCTAssertEqual(claudeTab.rootPane.surfaceRecovery(surfaceID)?.agentSessionID, "claude-sid-1001")

        reg.applyAgentChanges([
            surfaceID.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .antigravity, executable: "agy", pid: 1002, activity: .idle),
                subagents: []
            ),
        ])

        guard case let .snapshot(afterAgy) = reg.handle(.getSnapshot),
              let agyTab = afterAgy.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected snapshot after agy applyAgentChanges")
        }
        XCTAssertEqual(agyTab.rootPane.surfaceRecovery(surfaceID)?.agentSessionID, "agy-sid-1002")
    }

    func testDaemonRestartTerminatesOrphanedAgentAndWaitsForShellReadiness() throws {
        let surfaceID = UUID()
        let now = Date()
        let surface = PaneSurface(
            id: surfaceID,
            title: "Orphaned",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: "sess-orphan",
                cwd: root.path,
                preCrashActivity: .working,
                state: .exited,
                lastUpdatedAt: now
            )
        )
        let leaf = PaneLeaf(id: UUID(), surfaceID: surfaceID, surfaces: [surface], activeSurfaceID: surfaceID)
        var tab = Tab(id: UUID(), title: "Orphan", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        tab.paneAgents = [
            surfaceID.uuidString: AgentSnapshot(
                kind: .claudeCode,
                executable: "/usr/local/bin/claude",
                pid: 99991,
                activity: .working
            )
        ]
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            var reaped: [(AgentKind, Int32?, String?)] = []
            var sentResume: [(String, String)] = []
            func recordReap(_ kind: AgentKind, _ pid: Int32?, _ sid: String?) {
                lock.lock(); defer { lock.unlock() }
                reaped.append((kind, pid, sid))
            }
            func recordResume(_ key: String, _ cmd: String) {
                lock.lock(); defer { lock.unlock() }
                sentResume.append((key, cmd))
            }
            func snapshot() -> ([(AgentKind, Int32?, String?)], [(String, String)]) {
                lock.lock(); defer { lock.unlock() }
                return (reaped, sentResume)
            }
        }
        let box = EventBox()
        let resumeExp = expectation(description: "resume command sent after shell readiness")

        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            orphanReaper: { kind, pid, sessionID in
                box.recordReap(kind, pid, sessionID)
            },
            resumeWriter: { surfaceKey, command in
                box.recordResume(surfaceKey, command)
                resumeExp.fulfill()
            },
            shellReadinessTimeout: 2.0
        )
        self.registry = reg

        let (reapedBeforeReady, sentBeforeReady) = box.snapshot()

        XCTAssertEqual(reapedBeforeReady.count, 1)
        XCTAssertEqual(reapedBeforeReady.first?.0, .claudeCode)
        XCTAssertEqual(reapedBeforeReady.first?.1, 99991)
        XCTAssertEqual(reapedBeforeReady.first?.2, "sess-orphan")
        XCTAssertTrue(sentBeforeReady.isEmpty, "Must wait for shell readiness before sending resume command")

        reg.noteSurfaceOutput(surfaceKey: surfaceID.uuidString, data: Data("\u{1b}]133;A\u{07}".utf8))
        wait(for: [resumeExp], timeout: 2.0)

        let (_, sentAfterReady) = box.snapshot()
        XCTAssertEqual(sentAfterReady.count, 1)
        XCTAssertTrue(sentAfterReady.first?.1.contains("--resume sess-orphan") ?? false)
    }
}
