import XCTest
@testable import KouenCore
@testable import KouenIPC

final class AutomationSessionPlanTests: XCTestCase {
    func testFreshModePinsClaudeAndDoesNotPinCodex() {
        let claudePlan = AutomationSessionPlan.decide(
            mode: "fresh",
            kind: .claudeCode,
            lastSessionID: "11111111-1111-4111-8111-111111111111",
            transcriptExists: { _ in true },
            newID: { "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" }
        )
        XCTAssertEqual(claudePlan, .fresh(pinnedID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))

        let codexPlan = AutomationSessionPlan.decide(
            mode: "fresh",
            kind: .codex,
            lastSessionID: nil,
            transcriptExists: { _ in false },
            newID: { "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" }
        )
        XCTAssertEqual(codexPlan, .fresh(pinnedID: nil))
    }

    func testReuseModeWithUnsupportedAgentFallsBackToFreshWithoutPin() {
        let plan = AutomationSessionPlan.decide(
            mode: "reuse",
            kind: .codex,
            lastSessionID: "11111111-1111-4111-8111-111111111111",
            transcriptExists: { _ in true },
            newID: { "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" }
        )
        XCTAssertEqual(plan, .fresh(pinnedID: nil))
    }

    func testReuseModeWithNoOrInvalidPreviousSessionFallsBackWithPin() {
        let noPrev = AutomationSessionPlan.decide(
            mode: "reuse",
            kind: .claudeCode,
            lastSessionID: nil,
            transcriptExists: { _ in true },
            newID: { "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" }
        )
        XCTAssertEqual(
            noPrev,
            .freshFallback(reason: "no previous session", pinnedID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
        )

        let invalidPrev = AutomationSessionPlan.decide(
            mode: "reuse",
            kind: .claudeCode,
            lastSessionID: "not-a-uuid",
            transcriptExists: { _ in true },
            newID: { "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" }
        )
        XCTAssertEqual(
            invalidPrev,
            .freshFallback(reason: "no previous session", pinnedID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
        )
    }

    func testReuseModeWithMissingTranscriptFallsBackWithPin() {
        let plan = AutomationSessionPlan.decide(
            mode: "reuse",
            kind: .claudeCode,
            lastSessionID: "11111111-1111-4111-8111-111111111111",
            transcriptExists: { _ in false },
            newID: { "cccccccc-cccc-4ccc-8ccc-cccccccccccc" }
        )
        XCTAssertEqual(
            plan,
            .freshFallback(reason: "previous session not found", pinnedID: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")
        )
    }

    func testReuseModeWithExistingTranscriptResumes() {
        let existing = "11111111-1111-4111-8111-111111111111"
        let plan = AutomationSessionPlan.decide(
            mode: "reuse",
            kind: .claudeCode,
            lastSessionID: existing.uppercased(),
            transcriptExists: { $0 == existing },
            newID: { "dddddddd-dddd-4ddd-8ddd-dddddddddddd" }
        )
        XCTAssertEqual(plan, .resume(id: existing))
    }

    func testClaudeTranscriptExistsChecksProjectFolders() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kouen-transcript-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let projectDir = dir.appendingPathComponent("-tmp-my-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let id = "11111111-1111-4111-8111-111111111111"
        XCTAssertFalse(AutomationSessionPlan.claudeTranscriptExists(sessionID: id, projectsDir: dir))

        let transcript = projectDir.appendingPathComponent("\(id).jsonl")
        try Data("{}".utf8).write(to: transcript)
        XCTAssertTrue(AutomationSessionPlan.claudeTranscriptExists(sessionID: id, projectsDir: dir))
    }
}
