import Foundation
import KouenCore
import KouenIPC
import XCTest
@testable import KouenApp

final class SidebarPRFeedbackRouterTests: XCTestCase {
    func testDecodesAgentBridgePRFeedbackJSON() throws {
        let json = """
        {
          "pr": {
            "number": 42,
            "url": "https://github.com/Vit129/kouen-terminal/pull/42",
            "headSha": "aaaa1111bbbb2222cccc3333dddd4444eeee5555",
            "headRefName": "feat/pr-feedback-route"
          },
          "localHead": "ffff000011112222333344445555666677778888",
          "stale": true,
          "failedChecks": [
            {
              "name": "swift-test",
              "conclusion": "FAILURE",
              "detailsUrl": "https://github.com/Vit129/kouen-terminal/actions/runs/99/job/12",
              "logTail": "Assertion failed at line 10"
            }
          ],
          "threads": [
            {
              "path": "Apps/Kouen/Foo.swift",
              "line": 15,
              "isOutdated": false,
              "author": "reviewer",
              "body": "Handle nil case.",
              "diffHunk": "@@ -14,2 +14,3 @@\\n+let x = foo"
            }
          ],
          "prompt": "Fix these failing checks and address these review comments:"
        }
        """
        let decoded = try JSONDecoder().decode(AgentBridgePRFeedback.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.pr.number, 42)
        XCTAssertEqual(decoded.pr.headSha, "aaaa1111bbbb2222cccc3333dddd4444eeee5555")
        XCTAssertTrue(decoded.stale)
        XCTAssertTrue(decoded.hasFeedback)
        XCTAssertEqual(decoded.failedChecks.count, 1)
        XCTAssertEqual(decoded.failedChecks[0].name, "swift-test")
        XCTAssertEqual(decoded.threads.count, 1)
        XCTAssertEqual(decoded.threads[0].path, "Apps/Kouen/Foo.swift")
        XCTAssertEqual(decoded.threads[0].line, 15)
        XCTAssertEqual(decoded.threads[0].author, "reviewer")
    }

    func testResolveCLIPrefersOverridesThenPathAndStandardDirs() {
        let executablePaths: Set<String> = [
            "/custom/bin/agent-bridge",
            "/env/bin/agent-bridge",
            "/usr/local/bin/agent-bridge",
            "/home/user/.local/bin/agent-bridge",
        ]
        let isExec: (String) -> Bool = { executablePaths.contains($0) }

        XCTAssertEqual(
            SidebarPRFeedbackRouter.resolveCLI(
                settingsPath: "/custom/bin/agent-bridge",
                environment: ["AGENT_BRIDGE_BIN": "/env/bin/agent-bridge", "PATH": "/usr/local/bin"],
                homeDirectory: "/home/user",
                isExecutable: isExec
            ),
            "/custom/bin/agent-bridge"
        )

        XCTAssertEqual(
            SidebarPRFeedbackRouter.resolveCLI(
                settingsPath: nil,
                environment: ["AGENT_BRIDGE_BIN": "/env/bin/agent-bridge", "PATH": "/usr/local/bin"],
                homeDirectory: "/home/user",
                isExecutable: isExec
            ),
            "/env/bin/agent-bridge"
        )

        XCTAssertEqual(
            SidebarPRFeedbackRouter.resolveCLI(
                settingsPath: nil,
                environment: ["PATH": "/empty:/usr/local/bin"],
                homeDirectory: "/home/user",
                isExecutable: isExec
            ),
            "/usr/local/bin/agent-bridge"
        )

        XCTAssertEqual(
            SidebarPRFeedbackRouter.resolveCLI(
                settingsPath: nil,
                environment: ["PATH": "/empty"],
                homeDirectory: "/home/user",
                isExecutable: { $0 == "/home/user/.local/bin/agent-bridge" }
            ),
            "/home/user/.local/bin/agent-bridge"
        )

        XCTAssertNil(
            SidebarPRFeedbackRouter.resolveCLI(
                settingsPath: nil,
                environment: ["PATH": "/empty"],
                homeDirectory: "/home/user",
                isExecutable: { _ in false }
            )
        )
    }

    func testDecisionLogicForMissingCLIAndExitCodes() async {
        let (session, _) = makeSession(activity: .idle, cwd: "/wt")

        let missingDecision = await SidebarPRFeedbackRouter.fetchAndEvaluate(
            worktreePath: "/wt",
            sessionID: session.id,
            sessions: [session],
            environment: ["PATH": "/none"],
            homeDirectory: "/none",
            isExecutable: { _ in false },
            runner: { _, _, _ in
                XCTFail("Runner must not be invoked when CLI is missing")
                return ProcessResult(exitCode: 0, stdout: "")
            }
        )
        XCTAssertEqual(missingDecision, .error(SidebarPRFeedbackRouter.missingCLIError))

        let exit2 = await runFake(exitCode: 2, stdout: "", sessions: [session], sessionID: session.id)
        XCTAssertEqual(exit2, .error("No open PR found for this branch."))

        let exit3 = await runFake(exitCode: 3, stdout: "", sessions: [session], sessionID: session.id)
        XCTAssertEqual(exit3, .error("GitHub CLI (gh) is missing or not authenticated. Run 'gh auth login' and retry."))

        let badJSON = await runFake(exitCode: 0, stdout: "not json", sessions: [session], sessionID: session.id)
        XCTAssertEqual(badJSON, .error("Could not parse PR feedback output from agent-bridge."))
    }

    func testDecisionLogicForNothingToFixStaleAndSend() async {
        let (session, surfaceID) = makeSession(activity: .idle, cwd: "/wt")

        let emptyJSON = """
        {"pr":{"number":11,"url":"https://github.com/o/r/pull/11","headSha":"aaa"},"localHead":"aaa","stale":false,"failedChecks":[],"threads":[],"prompt":"Nothing to do."}
        """
        let emptyDecision = await runFake(exitCode: 0, stdout: emptyJSON, sessions: [session], sessionID: session.id)
        XCTAssertEqual(emptyDecision, .nothingToFix(prNumber: 11))

        let staleJSON = """
        {"pr":{"number":11,"url":"https://github.com/o/r/pull/11","headSha":"aaa11111"},"localHead":"bbb22222","stale":true,"failedChecks":[{"name":"ci","conclusion":"FAILURE","detailsUrl":null,"logTail":null}],"threads":[],"prompt":"Fix ci"}
        """
        let staleDecision = await runFake(exitCode: 0, stdout: staleJSON, sessions: [session], sessionID: session.id)
        XCTAssertEqual(
            staleDecision,
            .confirmStale(prompt: "Fix ci", targetSurfaceID: surfaceID, prNumber: 11, headSha: "aaa11111", localHead: "bbb22222")
        )

        let sendJSON = """
        {"pr":{"number":11,"url":"https://github.com/o/r/pull/11","headSha":"aaa11111"},"localHead":"aaa11111","stale":false,"failedChecks":[],"threads":[{"path":"a.swift","line":4,"isOutdated":false,"author":"alice","body":"Fix","diffHunk":null}],"prompt":"Address comments"}
        """
        let sendDecision = await runFake(exitCode: 0, stdout: sendJSON, sessions: [session], sessionID: session.id)
        XCTAssertEqual(sendDecision, .send(prompt: "Address comments", targetSurfaceID: surfaceID, prNumber: 11))

        let (busySession, _) = makeSession(activity: .working, cwd: "/wt")
        let busyDecision = await runFake(exitCode: 0, stdout: sendJSON, sessions: [busySession], sessionID: busySession.id)
        XCTAssertEqual(busyDecision, .error("Agent in this session is busy. Wait until it is idle before sending PR feedback."))

        let noAgentDecision = await runFake(exitCode: 0, stdout: sendJSON, sessions: [], sessionID: nil)
        XCTAssertEqual(noAgentDecision, .error("No active idle agent pane found in this session."))
    }

    private func runFake(
        exitCode: Int32,
        stdout: String,
        sessions: [SessionGroup],
        sessionID: SessionID?
    ) async -> SidebarPRFeedbackRouter.Decision {
        await SidebarPRFeedbackRouter.fetchAndEvaluate(
            worktreePath: "/wt",
            sessionID: sessionID,
            sessions: sessions,
            settingsPath: "/fake/agent-bridge",
            isExecutable: { $0 == "/fake/agent-bridge" },
            runner: { executable, arguments, directory in
                XCTAssertEqual(executable, "/fake/agent-bridge")
                XCTAssertEqual(arguments, ["pr-feedback", "--cwd", "/wt", "--json"])
                XCTAssertEqual(directory, "/wt")
                return ProcessResult(exitCode: exitCode, stdout: stdout)
            }
        )
    }

    private func makeSession(activity: AgentActivity, cwd: String) -> (SessionGroup, UUID) {
        let surfaceID = UUID()
        let surface = PaneSurface(id: surfaceID, title: "claude", cwd: cwd)
        let leaf = PaneLeaf(id: UUID(), surfaces: [surface], activeSurfaceID: surfaceID)
        let snapshot = AgentSnapshot(
            kind: .claudeCode,
            executable: "claude",
            pid: 123,
            activity: activity,
            lastActivityAt: Date()
        )
        let tab = Tab(
            id: UUID(),
            title: "Agent",
            cwd: cwd,
            rootPane: .leaf(leaf),
            agent: snapshot,
            paneAgents: [surfaceID.uuidString: snapshot],
            activePaneID: leaf.id
        )
        let session = SessionGroup(id: UUID(), name: "feat", tabs: [tab], activeTabID: tab.id)
        return (session, surfaceID)
    }
}
