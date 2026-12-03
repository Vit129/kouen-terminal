import XCTest
@testable import KouenCore
import KouenIPC

final class AgentReadinessDetectorTests: XCTestCase {

    // MARK: - Primary Signal (OSC 26 AgentActivity)

    func testIdleAndAwaitingActivityAreImmediatelyReady() {
        for kind: AgentKind in [.claudeCode, .codex, .gemini, .kiro, .copilot, .antigravity, .openClaw] {
            XCTAssertTrue(
                AgentReadinessDetector.isReady(activity: .idle, output: "", agentKind: kind),
                "\(kind) should be ready when activity == .idle"
            )
            XCTAssertTrue(
                AgentReadinessDetector.isReady(activity: .awaiting, output: "", agentKind: kind),
                "\(kind) should be ready when activity == .awaiting"
            )
        }
    }

    func testWorkingOrErroredActivityAloneIsNotReady() {
        XCTAssertFalse(AgentReadinessDetector.isReady(activity: .working, output: "Loading models...", agentKind: .claudeCode))
        XCTAssertFalse(AgentReadinessDetector.isReady(activity: .errored, output: "Error starting", agentKind: .gemini))
        XCTAssertFalse(AgentReadinessDetector.isReady(activity: nil, output: "", agentKind: .kiro))
    }

    // MARK: - Fallback Signal (Per-Agent Tail Prompt Regex)

    func testPerAgentReadyPromptSignatures() {
        let cases: [(AgentKind, String)] = [
            (.claudeCode, "\u{1b}[32mClaude Code v1.0\u{1b}[0m\n│ > │"),
            (.claudeCode, "Welcome!\n> Try \"refactor auth\""),
            (.codex, "OpenAI Codex\n›"),
            (.codex, "Ready\nSend a message"),
            (.gemini, "Gemini CLI\nType your message"),
            (.gemini, "✦"),
            (.kiro, "kiro-cli\n[kiro] >"),
            (.kiro, "kiro>"),
            (.copilot, "GitHub Copilot CLI\nEnter a prompt"),
            (.copilot, "copilot>"),
            (.antigravity, "Antigravity\nagy>"),
            (.openClaw, "OpenClaw\nopenclaw>"),
            (.aider, "Aider v0.80\n>"),
            (.goose, "Goose\nO)>"),
        ]

        for (kind, output) in cases {
            XCTAssertTrue(
                AgentReadinessDetector.isReady(activity: nil, output: output, agentKind: kind),
                "Expected \(kind) to be ready for output: \(output)"
            )
            XCTAssertTrue(
                AgentReadinessDetector.isReady(activity: .working, output: output, agentKind: kind),
                "Expected \(kind) fallback prompt match even if activity is still .working"
            )
        }
    }

    func testNonPromptBuildLogsAreNotReady() {
        let buildOutput = """
        Building KouenCore...
        Compiling AgentReadinessDetector.swift
        Finished in 2.3s
        """
        for kind: AgentKind in [.claudeCode, .codex, .gemini, .kiro, .copilot, .antigravity, .openClaw] {
            XCTAssertFalse(
                AgentReadinessDetector.isReady(activity: nil, output: buildOutput, agentKind: kind),
                "\(kind) must not false-positive on build logs"
            )
        }
    }

    func testCursorGUILauncherNeverMatchesOutputFallback() {
        XCTAssertFalse(AgentReadinessDetector.isReady(activity: nil, output: ">", agentKind: .cursor))
    }
}
