import XCTest
@testable import KouenCore
@testable import KouenIPC

final class AgentSessionValidatorTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("kouen-validator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func touch(_ rel: String) throws {
        let url = home.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("{}".utf8))
    }

    private func exists(_ kind: AgentKind, _ sid: String, mode: AgentSessionMode = .local, cwd: String? = "/tmp/proj") -> AgentSessionExistence {
        AgentSessionValidator.existence(kind: kind, sessionID: sid, cwd: cwd, mode: mode, home: home)
    }

    func testClaude() throws {
        XCTAssertEqual(exists(.claudeCode, "abc"), .unknown, "no ~/.claude at all → cannot prove")
        try touch(".claude/projects/-tmp-proj/abc.jsonl")
        XCTAssertEqual(exists(.claudeCode, "abc"), .exists)
        try touch(".claude/projects/-other/def.jsonl")
        XCTAssertEqual(exists(.claudeCode, "def"), .exists, "found via fallback scan")
        guard case .missing = exists(.claudeCode, "zzz") else { return XCTFail() }
        XCTAssertEqual(exists(.claudeCode, "zzz", mode: .cloud), .unknown)
    }

    func testAntigravityBrainDirAndMissing() throws {
        let sid = "986754e3-0000-0000-0000-000000000000"
        try touch(".gemini/antigravity-cli/other/x")
        guard case .missing = exists(.antigravity, sid) else { return XCTFail() }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity-cli/brain/\(sid)"), withIntermediateDirectories: true)
        XCTAssertEqual(exists(.antigravity, sid), .exists)
    }

    func testAntigravityUnreadableDBIsUnknown() throws {
        let sid = "986754e3-0000-0000-0000-000000000001"
        try touch(".gemini/antigravity-cli/conversation_summaries.db")
        XCTAssertEqual(exists(.antigravity, sid), .unknown)
    }

    func testCodex() throws {
        XCTAssertEqual(exists(.codex, "019a-1"), .unknown)
        try touch(".codex/sessions/2026/12/04/rollout-2026-12-04T10-00-00-019a-1.jsonl")
        XCTAssertEqual(exists(.codex, "019a-1"), .exists)
        guard case .missing = exists(.codex, "nope") else { return XCTFail() }
    }

    func testOtherProvidersAndHostileIDsAreUnknown() {
        XCTAssertEqual(exists(.gemini, "x"), .unknown)
        XCTAssertEqual(exists(.claudeCode, "../etc"), .unknown)
        XCTAssertEqual(exists(.claudeCode, ""), .unknown)
    }

    func testCopilotWithoutDBIsUnknown() {
        XCTAssertEqual(exists(.copilot, "abc"), .unknown)
    }
}
