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

        let freshRegistry = SurfaceRegistry(enableVersionBanner: false, sessionValidator: { _, _, _, _ in .unknown })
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
        XCTAssertEqual(workingRec?.state, .resuming)
        XCTAssertEqual(workingRec?.attemptCount, 1)
        XCTAssertNotNil(workingRec?.lastRespawnAttemptAt)

        let idleRec = restoredSurfaces[idleWithID]?.recovery
        XCTAssertEqual(idleRec?.state, .resuming)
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
            sessionValidator: { _, _, _, _ in .unknown },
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
            sessionValidator: { _, _, _, _ in .unknown },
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

    func testOrphanReaperDoesNotKillUnrelatedReusedPIDAndKillsProvenIdentity() {
        final class SignalBox: @unchecked Sendable {
            private let lock = NSLock()
            var signals: [(Int32, Int32)] = []
            func record(_ pid: Int32, _ sig: Int32) {
                lock.lock(); defer { lock.unlock() }
                signals.append((pid, sig))
            }
            func all() -> [(Int32, Int32)] {
                lock.lock(); defer { lock.unlock() }
                return signals
            }
        }

        let recordedAt = Date(timeIntervalSince1970: 1_000)
        // Reused PID: unrelated `node` dev server with ppid == 1 started AFTER pidRecordedAt, no matching session ID.
        let reusedBox = SignalBox()
        let reusedSeam = SurfaceRegistry.OrphanProcessSeam(
            isAlive: { _ in true },
            inspect: { _ in
                SurfaceRegistry.OrphanProcessInfo(
                    ppid: 1,
                    startTime: recordedAt.addingTimeInterval(30),
                    execName: "node"
                )
            },
            claudeSessionID: { _ in "other-session" },
            sendSignal: { pid, sig in reusedBox.record(pid, sig); return 0 },
            sleepMicroseconds: { _ in }
        )
        SurfaceRegistry.terminateIfOrphanedAgent(
            pid: 4242,
            kind: .claudeCode,
            expectedSessionID: "sess-123",
            pidRecordedAt: recordedAt,
            seam: reusedSeam
        )
        XCTAssertTrue(reusedBox.all().isEmpty, "Must not kill unrelated orphaned node process with reused PID")

        // Proven by start time (started before pidRecordedAt): killed.
        let provenStartBox = SignalBox()
        let provenStartSeam = SurfaceRegistry.OrphanProcessSeam(
            isAlive: { _ in provenStartBox.all().isEmpty },
            inspect: { _ in
                SurfaceRegistry.OrphanProcessInfo(
                    ppid: 1,
                    startTime: recordedAt.addingTimeInterval(-5),
                    execName: "node"
                )
            },
            claudeSessionID: { _ in nil },
            sendSignal: { pid, sig in provenStartBox.record(pid, sig); return 0 },
            sleepMicroseconds: { _ in }
        )
        SurfaceRegistry.terminateIfOrphanedAgent(
            pid: 4243,
            kind: .claudeCode,
            expectedSessionID: "sess-123",
            pidRecordedAt: recordedAt,
            seam: provenStartSeam
        )
        XCTAssertEqual(provenStartBox.all().map(\.1), [SIGTERM])

        // Proven by matching Claude session ID even when pidRecordedAt is nil: killed.
        let provenSIDBox = SignalBox()
        let provenSIDSeam = SurfaceRegistry.OrphanProcessSeam(
            isAlive: { _ in provenSIDBox.all().isEmpty },
            inspect: { _ in
                SurfaceRegistry.OrphanProcessInfo(
                    ppid: 1,
                    startTime: recordedAt.addingTimeInterval(60),
                    execName: "claude"
                )
            },
            claudeSessionID: { _ in "sess-123" },
            sendSignal: { pid, sig in provenSIDBox.record(pid, sig); return 0 },
            sleepMicroseconds: { _ in }
        )
        SurfaceRegistry.terminateIfOrphanedAgent(
            pid: 4244,
            kind: .claudeCode,
            expectedSessionID: "sess-123",
            pidRecordedAt: nil,
            seam: provenSIDSeam
        )
        XCTAssertEqual(provenSIDBox.all().map(\.1), [SIGTERM])
    }

    func testOrphanReaperRunsOffRecoveryPassAndOrdersResumeWriteAfterReap() throws {
        let now = Date()
        let surfaceID = UUID()
        let surface = PaneSurface(
            id: surfaceID,
            title: "Agent",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: "sess-async-reap",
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
                pid: 99992,
                activity: .working,
                lastActivityAt: now
            )
        ]
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        final class OrderBox: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            func append(_ event: String) {
                lock.lock(); defer { lock.unlock() }
                events.append(event)
            }
            func all() -> [String] {
                lock.lock(); defer { lock.unlock() }
                return events
            }
        }
        let order = OrderBox()
        let reapDoneExp = expectation(description: "async reap finished")
        let resumeExp = expectation(description: "resume written after reap")

        let initStart = Date()
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            asyncOrphanReaper: { _, _, _, _ in
                order.append("reap-start")
                Thread.sleep(forTimeInterval: 0.25)
                order.append("reap-end")
                reapDoneExp.fulfill()
            },
            resumeWriter: { _, _ in
                order.append("resume-write")
                resumeExp.fulfill()
            },
            shellReadinessTimeout: 2.0
        )
        let initElapsed = Date().timeIntervalSince(initStart)
        self.registry = reg

        XCTAssertLessThan(initElapsed, 0.2, "Recovery pass must not block on reaper SIGTERM wait")

        // Signal shell readiness immediately; resume write must still wait for reap-end.
        reg.noteSurfaceOutput(surfaceKey: surfaceID.uuidString, data: Data("\u{1b}]133;A\u{07}".utf8))
        wait(for: [reapDoneExp, resumeExp], timeout: 3.0)

        XCTAssertEqual(order.all(), ["reap-start", "reap-end", "resume-write"])
    }

    func testPromptMarkScanHandlesSplitEscapeSequenceAndMidUTF8Split() {
        // 1. Escape sequence split across PTY chunks (including a false-start ESC ] 1).
        var state1 = 0
        XCTAssertFalse(SurfaceRegistry.scanForPromptMark(Data("\u{1b}]1\u{1b}]133".utf8), matchedCount: &state1))
        XCTAssertTrue(SurfaceRegistry.scanForPromptMark(Data(";A\u{07}".utf8), matchedCount: &state1))

        // 2. Chunk ending mid-UTF-8 character (4-byte emoji split across chunks) with OSC 133;A.
        var state2 = 0
        var chunk1 = Data([0xF0, 0x9F]) // incomplete UTF-8 lead bytes
        chunk1.append(contentsOf: "\u{1b}]13".utf8)
        var chunk2 = Data("3;A\u{07}".utf8)
        chunk2.append(contentsOf: [0x9A, 0x80]) // trailing UTF-8 continuation bytes
        XCTAssertFalse(SurfaceRegistry.scanForPromptMark(chunk1, matchedCount: &state2))
        XCTAssertTrue(SurfaceRegistry.scanForPromptMark(chunk2, matchedCount: &state2))

        // 3. Single chunk containing invalid/incomplete UTF-8 alongside full OSC 133;A.
        var state3 = 0
        var invalidUTF8Chunk = Data([0xE2, 0x94]) // incomplete 3-byte UTF-8 sequence
        invalidUTF8Chunk.append(contentsOf: "\u{1b}]133;A\u{07}".utf8)
        XCTAssertTrue(SurfaceRegistry.scanForPromptMark(invalidUTF8Chunk, matchedCount: &state3))
    }

    func testFormatRestoreLogLineIncludesExpectedFieldsAndNeverPrintsFullSessionID() {
        let fullSID = "cf091cba-1234-5678-90ab-cdef12345678"
        let recoveredLine = SurfaceRegistry.formatRestoreLogLine(
            surfaceID: "8BEDD251-0000-0000-0000-000000000000",
            agentKind: .claudeCode,
            sessionID: fullSID,
            state: .recovered,
            resumeCommand: "claude --resume \(fullSID)"
        )
        XCTAssertTrue(recoveredLine.hasPrefix("restore "))
        XCTAssertTrue(recoveredLine.contains("surface=8BEDD251-0000-0000-0000-000000000000"))
        XCTAssertTrue(recoveredLine.contains("kind=claude-code"))
        XCTAssertTrue(recoveredLine.contains("sid=cf091cba"))
        XCTAssertTrue(recoveredLine.contains("state=recovered"))
        XCTAssertTrue(recoveredLine.contains("cmd=\"claude --resume cf091cba…\""))
        XCTAssertFalse(recoveredLine.contains(fullSID))

        let missingLine = SurfaceRegistry.formatRestoreLogLine(
            surfaceID: "11111111-2222-3333-4444-555555555555",
            agentKind: .claudeCode,
            sessionID: nil,
            state: .unresolved,
            resumeCommand: nil
        )
        XCTAssertTrue(missingLine.contains("sid=no"))
        XCTAssertTrue(missingLine.contains("state=unresolved"))
        XCTAssertTrue(missingLine.contains("cmd=none"))

        let shortSID = "abc123"
        let shortLine = SurfaceRegistry.formatRestoreLogLine(
            surfaceID: "22222222-2222-3333-4444-555555555555",
            agentKind: .claudeCode,
            sessionID: shortSID,
            state: .retryable,
            resumeCommand: nil
        )
        XCTAssertTrue(shortLine.contains("sid=yes"))
        XCTAssertFalse(shortLine.contains(shortSID))
        XCTAssertTrue(shortLine.contains("state=retryable"))
        XCTAssertTrue(shortLine.contains("cmd=none"))
    }

    func testDaemonRestartEmitsRestoreLogLineForClaudeRecoveryRecord() throws {
        let surfaceID = UUID()
        let fullSID = "cf091cba-1234-5678-90ab-cdef12345678"
        let surface = PaneSurface(
            id: surfaceID,
            title: "Claude",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: fullSID,
                cwd: root.path,
                preCrashActivity: .working,
                state: .exited,
                lastUpdatedAt: Date()
            )
        )
        let leaf = PaneLeaf(id: UUID(), surfaceID: surfaceID, surfaces: [surface], activeSurfaceID: surfaceID)
        let tab = Tab(id: UUID(), title: "Recovery", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        let persisted = SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id)
        try SessionStore().saveImmediately(persisted)

        let captured = LockedStrings()
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            resumeWriter: { _, _ in },
            log: { line in captured.append(line) }
        )
        self.registry = reg

        let restoreLines = captured.all().filter { $0.hasPrefix("restore ") }
        XCTAssertEqual(restoreLines.count, 1)
        let line = try XCTUnwrap(restoreLines.first)
        XCTAssertTrue(line.contains("surface=\(surfaceID.uuidString)"))
        XCTAssertTrue(line.contains("kind=claude-code"))
        XCTAssertTrue(line.contains("sid=cf091cba"))
        XCTAssertTrue(line.contains("state=resuming"))
        XCTAssertTrue(line.contains("cmd=\"claude --resume cf091cba…"))
        XCTAssertFalse(line.contains(fullSID))
    }

    func testDaemonRestartResumesSharedSessionIDInOriginalSurfaceOnlyAndClearsDuplicates() throws {
        let originalID = UUID()
        let dup1ID = UUID()
        let dup2ID = UUID()
        let sharedSID = "b197f592-1111-2222-3333-444455556666"
        let now = Date()

        func makeSurface(_ id: UUID, title: String) -> PaneSurface {
            PaneSurface(
                id: id,
                title: title,
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: sharedSID,
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .exited,
                    lastUpdatedAt: now
                )
            )
        }

        let leaf1 = PaneLeaf(id: UUID(), surfaceID: originalID, surfaces: [makeSurface(originalID, title: "Original")], activeSurfaceID: originalID)
        let leaf2 = PaneLeaf(id: UUID(), surfaceID: dup1ID, surfaces: [makeSurface(dup1ID, title: "Dup1")], activeSurfaceID: dup1ID)
        let leaf3 = PaneLeaf(id: UUID(), surfaceID: dup2ID, surfaces: [makeSurface(dup2ID, title: "Dup2")], activeSurfaceID: dup2ID)
        let tree = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .leaf(leaf1),
            second: .branch(direction: .vertical, ratio: 0.5, first: .leaf(leaf2), second: .leaf(leaf3))
        )
        let tab = Tab(id: UUID(), title: "Shared", cwd: root.path, rootPane: tree, activePaneID: leaf2.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let resumedSurfaces = LockedStrings()
        let resumeExp = expectation(description: "only original surface resumes")
        resumeExp.expectedFulfillmentCount = 1
        resumeExp.assertForOverFulfill = true

        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            resumeWriter: { surfaceKey, _ in
                resumedSurfaces.append(surfaceKey)
                resumeExp.fulfill()
            },
            shellReadinessTimeout: 2.0
        )
        self.registry = reg

        for id in [originalID, dup1ID, dup2ID] {
            reg.noteSurfaceOutput(surfaceKey: id.uuidString, data: Data("\u{1b}]133;A\u{07}".utf8))
        }
        wait(for: [resumeExp], timeout: 2.0)

        XCTAssertEqual(resumedSurfaces.all(), [originalID.uuidString])

        guard case let .snapshot(restored) = reg.handle(.getSnapshot),
              let restoredTab = restored.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected restored snapshot")
        }
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(originalID)?.agentSessionID, sharedSID)
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(originalID)?.state, .resuming)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup1ID)?.agentSessionID)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup2ID)?.agentSessionID)
    }

    func testExhaustedRetryablePaneDoesNotPoisonClaimsSoEligiblePaneResumes() throws {
        let originalID = UUID()
        let dup1ID = UUID()
        let dup2ID = UUID()
        let sharedSID = "b197f592-1111-2222-3333-444455556666"
        let now = Date()

        let originalSurface = PaneSurface(
            id: originalID,
            title: "Original",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: sharedSID,
                cwd: root.path,
                preCrashActivity: .working,
                state: .retryable,
                lastUpdatedAt: now.addingTimeInterval(-120),
                lastRespawnAttemptAt: now.addingTimeInterval(-120),
                attemptCount: AgentRecoveryPolicy.maxAutoAttempts
            )
        )
        let dup1Surface = PaneSurface(
            id: dup1ID,
            title: "Dup1",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: sharedSID,
                cwd: root.path,
                preCrashActivity: .working,
                state: .exited,
                lastUpdatedAt: now
            )
        )
        let dup2Surface = PaneSurface(
            id: dup2ID,
            title: "Dup2",
            recovery: PaneRecoveryInfo(
                agentKind: .claudeCode,
                agentSessionID: sharedSID,
                cwd: root.path,
                preCrashActivity: .working,
                state: .exited,
                lastUpdatedAt: now
            )
        )

        let leaf1 = PaneLeaf(id: UUID(), surfaceID: originalID, surfaces: [originalSurface], activeSurfaceID: originalID)
        let leaf2 = PaneLeaf(id: UUID(), surfaceID: dup1ID, surfaces: [dup1Surface], activeSurfaceID: dup1ID)
        let leaf3 = PaneLeaf(id: UUID(), surfaceID: dup2ID, surfaces: [dup2Surface], activeSurfaceID: dup2ID)
        let tree = PaneNode.branch(
            direction: .horizontal,
            ratio: 0.5,
            first: .leaf(leaf1),
            second: .branch(direction: .vertical, ratio: 0.5, first: .leaf(leaf2), second: .leaf(leaf3))
        )
        let tab = Tab(id: UUID(), title: "SharedRetryable", cwd: root.path, rootPane: tree, activePaneID: leaf2.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let resumedSurfaces = LockedStrings()
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            resumeWriter: { surfaceKey, _ in
                resumedSurfaces.append(surfaceKey)
            },
            shellReadinessTimeout: 0.2
        )
        self.registry = reg

        for id in [originalID, dup1ID, dup2ID] {
            reg.noteSurfaceOutput(surfaceKey: id.uuidString, data: Data("\u{1b}]133;A\u{07}".utf8))
        }
        Thread.sleep(forTimeInterval: 0.3)

        // The exhausted .retryable pane must not claim the SID: the first eligible pane resumes it.
        XCTAssertEqual(resumedSurfaces.all(), [dup1ID.uuidString])

        guard case let .snapshot(restored) = reg.handle(.getSnapshot),
              let restoredTab = restored.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected restored snapshot")
        }
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(dup1ID)?.agentSessionID, sharedSID)
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(dup1ID)?.state, .resuming)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(originalID)?.agentSessionID)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup2ID)?.agentSessionID)
    }

    func testApplyAgentChangesClearsDuplicateSessionIDFromOtherSurfaces() throws {
        let surfaceA = UUID()
        let surfaceB = UUID()
        let sharedSID = "b197f592-1111-2222-3333-444455556666"
        let leafA = PaneLeaf(
            id: UUID(),
            surfaceID: surfaceA,
            surfaces: [PaneSurface(
                id: surfaceA,
                title: "A",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: sharedSID,
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .retryable,
                    attemptCount: AgentRecoveryPolicy.maxAutoAttempts
                )
            )],
            activeSurfaceID: surfaceA
        )
        let leafB = PaneLeaf(
            id: UUID(),
            surfaceID: surfaceB,
            surfaces: [PaneSurface(id: surfaceB, title: "B")],
            activeSurfaceID: surfaceB
        )
        let tree = PaneNode.branch(direction: .horizontal, ratio: 0.5, first: .leaf(leafA), second: .leaf(leafB))
        let tab = Tab(id: UUID(), title: "LiveDedup", cwd: root.path, rootPane: tree, activePaneID: leafB.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in sharedSID },
            resumeWriter: { _, _ in }
        )
        self.registry = reg

        reg.applyAgentChanges([
            surfaceB.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 5050, activity: .working),
                subagents: []
            ),
        ])

        guard case let .snapshot(after) = reg.handle(.getSnapshot),
              let liveTab = after.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected snapshot after applyAgentChanges")
        }
        XCTAssertEqual(liveTab.rootPane.surfaceRecovery(surfaceB)?.agentSessionID, sharedSID)
        XCTAssertNil(liveTab.rootPane.surfaceRecovery(surfaceA)?.agentSessionID)
    }

    /// A resume that worked (the agent is live again with its session ID) must reset the
    /// attempt counter. Otherwise every successful restart still counts toward
    /// `maxAutoAttempts`, and after two restarts the pane stops auto-resuming for good
    /// (seen in production 2026-12-04: `state=retryable cmd=none` on the user's own pane).
    func testLiveAgentResetsAttemptCountSoLaterRestartsStillResume() throws {
        let surface = UUID()
        let sid = "b197f592-1111-2222-3333-444455556666"
        let leaf = PaneLeaf(
            id: UUID(),
            surfaceID: surface,
            surfaces: [PaneSurface(
                id: surface,
                title: "A",
                recovery: PaneRecoveryInfo(
                    agentKind: .claudeCode,
                    agentSessionID: sid,
                    cwd: root.path,
                    preCrashActivity: .working,
                    state: .recovered,
                    attemptCount: AgentRecoveryPolicy.maxAutoAttempts
                )
            )],
            activeSurfaceID: surface
        )
        let tab = Tab(id: UUID(), title: "Reset", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))

        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in sid },
            resumeWriter: { _, _ in }
        )
        self.registry = reg

        reg.applyAgentChanges([
            surface.uuidString: AgentDetector.AgentDetection(
                primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 6060, activity: .working),
                subagents: []
            ),
        ])

        guard case let .snapshot(after) = reg.handle(.getSnapshot),
              let rec = after.workspaces.first?.sessions.first?.tabs.first?.rootPane.surfaceRecovery(surface) else {
            return XCTFail("Expected snapshot after applyAgentChanges")
        }
        XCTAssertEqual(rec.attemptCount, 0)
        XCTAssertTrue(AgentRecoveryPolicy.canAutoResume(rec), "pane must be able to auto-resume on the next restart")
    }

    // MARK: Expired-session recovery regressions

    /// `claude rc` has no session ID: the pane must run the same command, in its own folder,
    /// after a restart. It also must not resume the session that ran in the pane before it.
    func testClaudeRemoteControlServerIsRunAgainAfterRestart() throws {
        let surface = UUID()
        let key = surface.uuidString
        let folder = root.appendingPathComponent("served", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: "old-session", cwd: folder.path,
            preCrashActivity: .idle, state: .exited, wasAgentActive: false))
        let first = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in nil },
            resumeWriter: { _, _ in },
            agentArguments: { $0 == 4242 ? ["claude", "-n", "Personal", "rc"] : nil }
        )
        self.registry = first
        first.applyAgentChanges([key: AgentDetector.AgentDetection(
            primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 4242, activity: .working),
            subagents: [])])
        var rec = try XCTUnwrap(firstTab(first)?.rootPane.surfaceRecovery(surface))
        XCTAssertEqual(rec.relaunchCommand, "command claude -n Personal rc")
        XCTAssertNil(rec.agentSessionID)

        rec.cwd = folder.path
        rec.agentPIDAtSave = nil
        first.stopMonitoring()
        if case let .snapshot(snap) = first.handle(.getSnapshot) {
            for ws in snap.workspaces { _ = first.handle(.closeWorkspace(id: ws.id)) }
        }
        try saveSingleSurface(surface, rec: rec)

        let typed = LockedStrings()
        let written = expectation(description: "relaunch command typed")
        let second = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            asyncOrphanReaper: { _, _, _, _ in },
            resumeWriter: { _, command in typed.append(command); written.fulfill() },
            shellReadinessTimeout: 0.1,
            resumeVerificationDelays: []
        )
        self.registry = second
        wait(for: [written], timeout: 10)
        XCTAssertEqual(typed.all(), ["command claude -n Personal rc"])
        let restored = try XCTUnwrap(firstTab(second)?.rootPane.surfaceRecovery(surface))
        XCTAssertEqual(restored.state, .resuming)
        // The child process changes folder just after the spawn, so wait for it.
        let expected = folder.resolvingSymlinksInPath().path
        let inFolder = expectation(for: NSPredicate { _, _ in
            second.spawnedCwdForTesting(surfaceID: key)
                .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expected
        }, evaluatedWith: nil)
        wait(for: [inFolder], timeout: 10)
    }

    private func saveSingleSurface(_ surface: UUID, rec: PaneRecoveryInfo, staleAgent: AgentSnapshot? = nil) throws {
        let leaf = PaneLeaf(
            id: UUID(), surfaceID: surface,
            surfaces: [PaneSurface(id: surface, title: "A", recovery: rec)],
            activeSurfaceID: surface
        )
        var tab = Tab(id: UUID(), title: "T", cwd: root.path, rootPane: .leaf(leaf), activePaneID: leaf.id)
        if let staleAgent {
            tab.agent = staleAgent
            tab.paneAgents = [surface.uuidString: staleAgent]
            tab.subagents = [staleAgent]
        }
        let session = SessionGroup(id: UUID(), name: "main", tabs: [tab], activeTabID: tab.id)
        let workspace = Workspace(id: UUID(), name: "Main", sessions: [session], activeSessionID: session.id)
        try SessionStore().saveImmediately(SessionSnapshot(workspaces: [workspace], activeWorkspaceID: workspace.id))
    }

    private func firstTab(_ reg: SurfaceRegistry) -> Tab? {
        guard case let .snapshot(snap) = reg.handle(.getSnapshot) else { return nil }
        return snap.workspaces.first?.sessions.first?.tabs.first
    }

    /// RC-5 + expiry pre-flight: a saved session confirmed missing lands in .expired (no resume typed) and
    /// stale pre-restart agent chips are cleared for every non-resumed pane.
    func testMissingSessionRestoresAsExpiredAndClearsStaleAgentChips() throws {
        let surface = UUID()
        let stale = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 66105, activity: .working)
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: "sess-gone", cwd: root.path,
            preCrashActivity: .working, state: .exited
        ), staleAgent: stale)
        let writes = LockedStrings()
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .missing(reason: "transcript gone") },
            resumeWriter: { _, cmd in writes.append(cmd) },
            shellReadinessTimeout: 0.2
        )
        self.registry = reg
        Thread.sleep(forTimeInterval: 0.4)
        let tab = try XCTUnwrap(firstTab(reg))
        let rec = try XCTUnwrap(tab.rootPane.surfaceRecovery(surface))
        XCTAssertEqual(rec.state, .expired)
        XCTAssertEqual(rec.failureReason, "transcript gone")
        XCTAssertTrue(writes.all().isEmpty, "expired sessions are never auto-resumed or replaced with a fresh spawn")
        XCTAssertNil(tab.agent)
        XCTAssertNil(tab.paneAgents)
        XCTAssertNil(tab.subagents)
    }

    func testRetryableAndUnresolvedPanesHaveNoStaleAgentChips() throws {
        let surface = UUID()
        let stale = AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 57590, activity: .working)
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: nil, cwd: root.path,
            preCrashActivity: .working, state: .exited
        ), staleAgent: stale)
        let reg = SurfaceRegistry(enableVersionBanner: false, sessionValidator: { _, _, _, _ in .unknown }, resumeWriter: { _, _ in })
        self.registry = reg
        let tab = try XCTUnwrap(firstTab(reg))
        XCTAssertEqual(tab.rootPane.surfaceRecovery(surface)?.state, .unresolved)
        XCTAssertNil(tab.agent)
        XCTAssertNil(tab.paneAgents)
    }

    /// RC-6: an agent that disappears while its shell is alive was exited by the user.
    func testAgentExitingToShellMarksWasAgentActiveFalse() throws {
        let surface = UUID()
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: "sid-live", cwd: root.path,
            preCrashActivity: .working, state: .exited
        ))
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in "sid-live" },
            resumeWriter: { _, _ in }
        )
        self.registry = reg
        let key = surface.uuidString
        reg.applyAgentChanges([key: AgentDetector.AgentDetection(
            primary: AgentSnapshot(kind: .claudeCode, executable: "claude", pid: 7001, activity: .working), subagents: [])])
        XCTAssertEqual(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.wasAgentActive, true)
        XCTAssertEqual(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.agentPIDAtSave, 7001)
        reg.applyAgentChanges([key: AgentDetector.AgentDetection(primary: nil, subagents: [])])
        let rec = try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface))
        XCTAssertFalse(rec.wasAgentActive)
        XCTAssertEqual(rec.state, .exited)
        XCTAssertEqual(AgentRecoveryPolicy.classifyOnRestore(info: rec, isAlreadyLive: false).state, .exited)
    }

    /// Part 2 runtime expiry: resume typed, CLI printed "No conversation found" and the shell is back.
    func testRuntimeResumeFailureBecomesExpiredThenStartFreshAndDismiss() throws {
        let surface = UUID()
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: "sess-x", cwd: root.path,
            preCrashActivity: .working, state: .resuming
        ))
        let reg = SurfaceRegistry(enableVersionBanner: false, sessionValidator: { _, _, _, _ in .unknown }, resumeWriter: { _, _ in })
        self.registry = reg
        let key = surface.uuidString
        // Restore re-classifies on startup; force the resuming state for this unit.
        var seeded = try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface))
        seeded.state = .resuming
        seeded.agentSessionID = "sess-x"
        reg.testSetRecovery(seeded, forSurfaceKey: key)

        reg.noteSurfaceOutput(surfaceKey: key, data: Data("\u{1b}]133;D;1\u{07}".utf8))
        let pending = reg.evaluateResumeVerification(
            surfaceKey: key, pty: nil, outputTail: "", exitCode: nil, shellInForeground: false, isFinalCheck: false)
        XCTAssertEqual(pending, .pending)
        let outcome = reg.evaluateResumeVerification(
            surfaceKey: key, pty: nil, outputTail: "Error: No conversation found with session ID: sess-x",
            exitCode: 1, shellInForeground: true, isFinalCheck: false)
        XCTAssertEqual(outcome, .expired)
        var rec = try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface))
        XCTAssertEqual(rec.state, .expired)
        XCTAssertNotNil(rec.failureReason)

        // Manual retry is refused for an expired session.
        guard case .error = reg.handle(.retrySurfaceRecovery(surfaceID: key)) else { return XCTFail("retry must be refused") }

        guard case .ok = reg.handle(.startFreshSurfaceRecovery(surfaceID: key)) else { return XCTFail("start fresh failed") }
        rec = try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface))
        XCTAssertNil(rec.agentSessionID)
        XCTAssertNil(rec.failureReason)
        XCTAssertEqual(rec.state, .exited)

        guard case .ok = reg.handle(.dismissSurfaceRecovery(surfaceID: key)) else { return XCTFail("dismiss failed") }
        XCTAssertFalse(try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface)).wasAgentActive)
    }

    func testTransientResumeFailureBecomesRetryable() throws {
        let surface = UUID()
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: "sess-y", cwd: root.path, preCrashActivity: .working, state: .exited))
        let reg = SurfaceRegistry(enableVersionBanner: false, sessionValidator: { _, _, _, _ in .unknown }, resumeWriter: { _, _ in })
        self.registry = reg
        var seeded = try XCTUnwrap(firstTab(reg)?.rootPane.surfaceRecovery(surface))
        seeded.state = .resuming
        reg.testSetRecovery(seeded, forSurfaceKey: surface.uuidString)
        let outcome = reg.evaluateResumeVerification(
            surfaceKey: surface.uuidString, pty: nil, outputTail: "network unreachable", exitCode: 1,
            shellInForeground: true, isFinalCheck: false)
        XCTAssertEqual(outcome, .retryable)
        XCTAssertEqual(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.state, .retryable)
    }

    /// RC-2: session ID file appears after first detection; a later retry (no activity flip) fills it in.
    func testRetryUnresolvedSessionIDsFillsLateSessionID() throws {
        let surface = UUID()
        let key = surface.uuidString
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .claudeCode, agentSessionID: nil, cwd: root.path, preCrashActivity: .idle, state: .exited))
        final class Box: @unchecked Sendable { let l = NSLock(); var v: String?
            func get() -> String? { l.lock(); defer { l.unlock() }; return v }
            func set(_ x: String?) { l.lock(); v = x; l.unlock() } }
        let box = Box()
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in box.get() },
            resumeWriter: { _, _ in }
        )
        self.registry = reg
        AgentDetector.setActivity(.working, kind: .claudeCode, forSurfaceKey: key)
        defer { AgentDetector.setActivity(.idle, kind: .claudeCode, forSurfaceKey: key) }
        guard AgentDetector.snapshot(forSurfaceKey: key) != nil else {
            throw XCTSkip("detector hint did not yield a snapshot in this environment")
        }
        reg.retryUnresolvedSessionIDs()
        XCTAssertNil(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.agentSessionID)
        box.set("late-sid-1234")
        reg.retryUnresolvedSessionIDs()
        XCTAssertEqual(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.agentSessionID, "late-sid-1234")
        reg.prepareForShutdown()
        let persisted = try XCTUnwrap(SessionStore().load())
        XCTAssertEqual(persisted.workspaces.first?.sessions.first?.tabs.first?.rootPane.surfaceRecovery(surface)?.agentSessionID, "late-sid-1234")
    }

    /// RC-4: an idle pane keeps its bound session; a heuristic resolver hit for a sibling is ignored.
    func testIdlePaneKeepsBoundSessionAgainstSiblingConversation() throws {
        let surface = UUID()
        try saveSingleSurface(surface, rec: PaneRecoveryInfo(
            agentKind: .antigravity, agentSessionID: "af6f2b3b-own", cwd: root.path, preCrashActivity: .idle, state: .exited))
        let reg = SurfaceRegistry(
            enableVersionBanner: false,
            sessionValidator: { _, _, _, _ in .unknown },
            sessionIDResolver: { _, _, _ in "7a33fb23-sibling" },
            resumeWriter: { _, _ in }
        )
        self.registry = reg
        reg.applyAgentChanges([surface.uuidString: AgentDetector.AgentDetection(
            primary: AgentSnapshot(kind: .antigravity, executable: "agy", pid: 9100, activity: .idle), subagents: [])])
        XCTAssertEqual(firstTab(reg)?.rootPane.surfaceRecovery(surface)?.agentSessionID, "af6f2b3b-own")
    }

    func test_antigravityOpenFilesRegexMatchesPresenceLock() {
        let out = "n/Users/x/.gemini/antigravity-cli/presence/986754e3-1111-2222-3333-444455556666.lock\n"
        XCTAssertEqual(AntigravitySessionLocator.conversationIDFromOpenFiles(out), "986754e3-1111-2222-3333-444455556666")
    }

    /// RC-1: an agent still parented by its (orphaned) login shell is reaped along with that shell.
    func testOrphanReaperKillsAgentParentedByOrphanedShell() {
        final class Rec: @unchecked Sendable { let l = NSLock(); var s: [(Int32, Int32)] = []
            func add(_ p: Int32, _ g: Int32) { l.lock(); s.append((p, g)); l.unlock() }
            func all() -> [(Int32, Int32)] { l.lock(); defer { l.unlock() }; return s } }
        let rec = Rec()
        let recordedAt = Date(timeIntervalSince1970: 1_000)
        let seam = SurfaceRegistry.OrphanProcessSeam(
            isAlive: { pid in !rec.all().contains { $0.0 == pid && $0.1 == SIGTERM } },
            inspect: { pid in
                pid == 57591
                    ? SurfaceRegistry.OrphanProcessInfo(ppid: 56486, startTime: recordedAt.addingTimeInterval(-5), execName: "agy")
                    : SurfaceRegistry.OrphanProcessInfo(ppid: 1, startTime: recordedAt.addingTimeInterval(-50), execName: "zsh")
            },
            claudeSessionID: { _ in nil },
            sendSignal: { pid, sig in rec.add(pid, sig); return 0 },
            sleepMicroseconds: { _ in }
        )
        SurfaceRegistry.terminateIfOrphanedAgent(pid: 57591, kind: .antigravity, pidRecordedAt: recordedAt, seam: seam)
        XCTAssertTrue(rec.all().contains { $0.0 == 57591 && $0.1 == SIGTERM })
        XCTAssertTrue(rec.all().contains { $0.0 == 56486 && $0.1 == SIGHUP })

        // A non-orphan parent (live shell owned by someone else) is never touched.
        let live = Rec()
        let liveSeam = SurfaceRegistry.OrphanProcessSeam(
            isAlive: { _ in true },
            inspect: { pid in
                pid == 60001
                    ? SurfaceRegistry.OrphanProcessInfo(ppid: 500, startTime: recordedAt.addingTimeInterval(-5), execName: "agy")
                    : SurfaceRegistry.OrphanProcessInfo(ppid: 400, startTime: recordedAt.addingTimeInterval(-50), execName: "zsh")
            },
            claudeSessionID: { _ in nil },
            sendSignal: { pid, sig in live.add(pid, sig); return 0 },
            sleepMicroseconds: { _ in }
        )
        SurfaceRegistry.terminateIfOrphanedAgent(pid: 60001, kind: .antigravity, pidRecordedAt: recordedAt, seam: liveSeam)
        XCTAssertTrue(live.all().isEmpty)
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        items.append(s)
    }
    func all() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}
