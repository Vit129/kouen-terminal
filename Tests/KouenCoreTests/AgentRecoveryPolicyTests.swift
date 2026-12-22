import XCTest
@testable import KouenCore
@testable import KouenIPC

final class AgentRecoveryPolicyTests: XCTestCase {
    func testClassifyOnRestoreAlreadyLiveReturnsRecoveredWithoutCommand() {
        let info = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: "sess-123",
            cwd: "/tmp/repo",
            preCrashActivity: .working
        )
        let decision = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: true,
            mode: .local
        )
        XCTAssertEqual(decision.state, .recovered)
        XCTAssertNil(decision.resumeCommand)
    }

    func testClassifyOnRestoreIdleResumesWhenSessionIDExistsAndExitsWithoutIt() {
        let now = Date(timeIntervalSince1970: 2_000)
        var idleWithID = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: "sess-123",
            cwd: "/tmp/repo",
            preCrashActivity: .idle
        )
        let resumed = AgentRecoveryPolicy.classifyOnRestore(
            info: idleWithID,
            isAlreadyLive: false,
            mode: .local,
            now: now
        )
        XCTAssertEqual(resumed.state, .resuming)
        XCTAssertEqual(resumed.resumeCommand, "claude --resume sess-123")

        idleWithID.attemptCount = AgentRecoveryPolicy.maxAutoAttempts
        let capped = AgentRecoveryPolicy.classifyOnRestore(
            info: idleWithID,
            isAlreadyLive: false,
            mode: .local,
            now: now.addingTimeInterval(60)
        )
        XCTAssertEqual(capped.state, .retryable)
        XCTAssertNil(capped.resumeCommand)

        let idleMissingID = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: nil,
            cwd: "/tmp/repo",
            preCrashActivity: .idle
        )
        let exitedMissing = AgentRecoveryPolicy.classifyOnRestore(
            info: idleMissingID,
            isAlreadyLive: false,
            mode: .local
        )
        XCTAssertEqual(exitedMissing.state, .exited)
        XCTAssertNil(exitedMissing.resumeCommand)

        let idleUnsupported = PaneRecoveryInfo(
            agentKind: .cursor,
            agentSessionID: "sess-cursor",
            cwd: "/tmp/repo",
            preCrashActivity: .idle
        )
        let exitedUnsupported = AgentRecoveryPolicy.classifyOnRestore(
            info: idleUnsupported,
            isAlreadyLive: false,
            mode: .local
        )
        XCTAssertEqual(exitedUnsupported.state, .exited)
        XCTAssertNil(exitedUnsupported.resumeCommand)
    }

    func testClassifyOnRestoreMissingSessionIDOrUnsupportedReturnsUnresolved() {
        let missingID = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: nil,
            cwd: "/tmp/repo",
            preCrashActivity: .working
        )
        XCTAssertEqual(
            AgentRecoveryPolicy.classifyOnRestore(info: missingID, isAlreadyLive: false).state,
            .unresolved
        )

        let unsupported = PaneRecoveryInfo(
            agentKind: .cursor,
            agentSessionID: "sess-1",
            cwd: "/tmp/repo",
            preCrashActivity: .working
        )
        XCTAssertEqual(
            AgentRecoveryPolicy.classifyOnRestore(info: unsupported, isAlreadyLive: false).state,
            .unresolved
        )
    }

    func testClassifyOnRestoreBuildsResumeCommandAndEnforcesThrottleAndMaxAttempts() {
        let now = Date(timeIntervalSince1970: 1_000)
        var info = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: "sess-abc",
            cwd: "/tmp/repo",
            preCrashActivity: .awaiting,
            lastUpdatedAt: now,
            lastRespawnAttemptAt: nil,
            attemptCount: 0
        )

        let first = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: false,
            mode: .local,
            now: now
        )
        XCTAssertEqual(first.state, .resuming)
        XCTAssertEqual(first.resumeCommand, "claude --resume sess-abc")

        // Within 30s throttle -> retryable, no auto-resume
        info.attemptCount = 1
        info.lastRespawnAttemptAt = now
        let throttled = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: false,
            mode: .local,
            now: now.addingTimeInterval(10)
        )
        XCTAssertEqual(throttled.state, .retryable)
        XCTAssertNil(throttled.resumeCommand)

        // After throttle, maxAttempts reached -> retryable
        info.attemptCount = AgentRecoveryPolicy.maxAutoAttempts
        let capped = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: false,
            mode: .local,
            now: now.addingTimeInterval(60)
        )
        XCTAssertEqual(capped.state, .retryable)
        XCTAssertNil(capped.resumeCommand)

        // Manual retry still works
        XCTAssertEqual(
            AgentRecoveryPolicy.manualRetryCommand(info: info, mode: .local),
            "claude --resume sess-abc"
        )
    }

    func testClassifyOnRestoreSkipsDuplicateLiveSessionID() {
        let info = PaneRecoveryInfo(
            agentKind: .codex,
            agentSessionID: "codex-99",
            cwd: "/tmp/repo",
            preCrashActivity: .working
        )
        let decision = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: false,
            liveSessionIDs: ["codex-99"],
            mode: .local
        )
        XCTAssertEqual(decision.state, .recovered)
        XCTAssertNil(decision.resumeCommand)
    }

    func testPaneSurfaceDecodesLegacyJSONWithoutRecovery() throws {
        let legacyJSON = #"{"id":"11111111-1111-1111-1111-111111111111","title":"Shell"}"#
        let decoded = try JSONDecoder().decode(PaneSurface.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.recovery)
        XCTAssertNil(decoded.pid)
        XCTAssertEqual(decoded.title, "Shell")
    }

    // MARK: Expired-session recovery

    private func info(_ kind: AgentKind = .claudeCode, sid: String? = "sess-1", activity: AgentActivity = .working) -> PaneRecoveryInfo {
        PaneRecoveryInfo(agentKind: kind, agentSessionID: sid, cwd: "/tmp/repo", preCrashActivity: activity)
    }

    func testInactiveAgentNeverResumes() {
        var i = info()
        i.wasAgentActive = false
        let d = AgentRecoveryPolicy.classifyOnRestore(info: i, isAlreadyLive: false)
        XCTAssertEqual(d.state, .exited)
        XCTAssertNil(d.resumeCommand)
    }

    func testMissingSessionIsExpiredWithReasonAndNoCommand() {
        let d = AgentRecoveryPolicy.classifyOnRestore(
            info: info(), isAlreadyLive: false, sessionExistence: .missing(reason: "gone"))
        XCTAssertEqual(d.state, .expired)
        XCTAssertNil(d.resumeCommand)
        XCTAssertEqual(d.failureReason, "gone")
    }

    func testUnknownExistenceStillResumes() {
        let d = AgentRecoveryPolicy.classifyOnRestore(
            info: info(), isAlreadyLive: false, sessionExistence: .unknown)
        XCTAssertEqual(d.state, .resuming)
        XCTAssertEqual(d.resumeCommand, "claude --resume sess-1")
    }

    func testManualRetryRefusesExpiredAndFreshLaunchBuilds() {
        var i = info()
        i.state = .expired
        XCTAssertNil(AgentRecoveryPolicy.manualRetryCommand(info: i))
        XCTAssertNotNil(AgentRecoveryPolicy.freshLaunchCommand(info: i))
        XCTAssertNil(AgentRecoveryPolicy.freshLaunchCommand(info: info(.generic)))
    }

    func testClassifyRuntimeResumeFailure() {
        for text in ["No conversation found with session ID: abc", "Error: Session not found", "Conversation 1234 not found", "session expired"] {
            guard case .sessionExpired = AgentRecoveryPolicy.classifyRuntimeResumeFailure(outputTail: text, exitCode: 1, kind: .claudeCode) else {
                return XCTFail("expected expired for \(text)")
            }
        }
        for (text, code) in [("getaddrinfo ENOTFOUND api.anthropic.com", Int32(1)), ("zsh: command not found: claude", 127)] {
            guard case .transientFailure = AgentRecoveryPolicy.classifyRuntimeResumeFailure(outputTail: text, exitCode: code, kind: .claudeCode) else {
                return XCTFail("expected transient for \(text)")
            }
        }
    }

    func testLegacyV20RecoveryJSONDecodesWithDefaults() throws {
        let json = #"{"agentKind":"claude-code","agentSessionID":"s","cwd":"/x","preCrashActivity":"working","state":"retryable","lastUpdatedAt":0,"attemptCount":2}"#
        let dec = JSONDecoder()
        let rec = try dec.decode(PaneRecoveryInfo.self, from: Data(json.utf8))
        XCTAssertTrue(rec.wasAgentActive)
        XCTAssertNil(rec.failureReason)
        XCTAssertEqual(rec.attemptCount, 2)
        let exited = try dec.decode(PaneRecoveryInfo.self, from: Data(json.replacingOccurrences(of: "retryable", with: "exited").utf8))
        XCTAssertFalse(exited.wasAgentActive)
        let round = try JSONDecoder().decode(PaneRecoveryInfo.self, from: JSONEncoder().encode(rec))
        XCTAssertEqual(round, rec)
    }

    private func relaunchInfo(kind: AgentKind, activity: AgentActivity, sid: String? = nil) -> PaneRecoveryInfo {
        PaneRecoveryInfo(
            agentKind: kind, agentSessionID: sid, cwd: "/tmp/repo",
            preCrashActivity: activity, relaunchCommand: "command x"
        )
    }

    func testRelaunchCommandRunsWhenThereIsNoSessionID() {
        for activity in [AgentActivity.working, .idle] {
            let decision = AgentRecoveryPolicy.classifyOnRestore(
                info: relaunchInfo(kind: .claudeCode, activity: activity), isAlreadyLive: false)
            XCTAssertEqual(decision.state, .resuming)
            XCTAssertEqual(decision.resumeCommand, "command x")
        }
        let agy = AgentRecoveryPolicy.classifyOnRestore(
            info: relaunchInfo(kind: .antigravity, activity: .idle), isAlreadyLive: false)
        XCTAssertEqual(agy.resumeCommand, "command x")
    }

    /// A working agy had a conversation we could not identify: a blank one must not hide that.
    func testWorkingAgyWithoutSessionIDStaysUnresolved() {
        let decision = AgentRecoveryPolicy.classifyOnRestore(
            info: relaunchInfo(kind: .antigravity, activity: .working), isAlreadyLive: false)
        XCTAssertEqual(decision.state, .unresolved)
        XCTAssertNil(decision.resumeCommand)
    }

    func testSessionIDWinsOverRelaunchCommand() {
        let decision = AgentRecoveryPolicy.classifyOnRestore(
            info: relaunchInfo(kind: .antigravity, activity: .idle, sid: "conv-1"), isAlreadyLive: false)
        XCTAssertEqual(decision.resumeCommand, "agy --conversation conv-1")
    }

    func testRelaunchRespectsUserExitAttemptCapAndManualRetry() {
        var info = relaunchInfo(kind: .claudeCode, activity: .idle)
        info.attemptCount = AgentRecoveryPolicy.maxAutoAttempts
        XCTAssertEqual(AgentRecoveryPolicy.classifyOnRestore(info: info, isAlreadyLive: false).state, .retryable)
        XCTAssertEqual(AgentRecoveryPolicy.manualRetryCommand(info: info), "command x")
        info.attemptCount = 0
        info.wasAgentActive = false
        XCTAssertEqual(AgentRecoveryPolicy.classifyOnRestore(info: info, isAlreadyLive: false).state, .exited)
    }
}
