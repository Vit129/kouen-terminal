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
        XCTAssertEqual(resumed.state, .recovered)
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
        XCTAssertEqual(first.state, .recovered)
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
}
