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

    func testClassifyOnRestoreIdleReturnsExited() {
        let info = PaneRecoveryInfo(
            agentKind: .claudeCode,
            agentSessionID: "sess-123",
            cwd: "/tmp/repo",
            preCrashActivity: .idle
        )
        let decision = AgentRecoveryPolicy.classifyOnRestore(
            info: info,
            isAlreadyLive: false,
            mode: .local
        )
        XCTAssertEqual(decision.state, .exited)
        XCTAssertNil(decision.resumeCommand)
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
        XCTAssertEqual(decoded.title, "Shell")
    }
}
