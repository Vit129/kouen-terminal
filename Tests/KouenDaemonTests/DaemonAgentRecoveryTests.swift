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
        XCTAssertTrue(line.contains("state=recovered"))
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
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(originalID)?.state, .recovered)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup1ID)?.agentSessionID)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup2ID)?.agentSessionID)
    }

    func testDaemonRestartDoesNotStealResumeToNewerSurfaceWhenOriginalIsRetryable() throws {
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

        XCTAssertTrue(resumedSurfaces.all().isEmpty, "Newer duplicate surfaces must not steal resume when original is retryable")

        guard case let .snapshot(restored) = reg.handle(.getSnapshot),
              let restoredTab = restored.workspaces.first?.sessions.first?.tabs.first else {
            return XCTFail("Expected restored snapshot")
        }
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(originalID)?.state, .retryable)
        XCTAssertEqual(restoredTab.rootPane.surfaceRecovery(originalID)?.agentSessionID, sharedSID)
        XCTAssertNil(restoredTab.rootPane.surfaceRecovery(dup1ID)?.agentSessionID)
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
