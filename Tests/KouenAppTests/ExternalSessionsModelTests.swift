import KouenIPC
import KouenSettings
import XCTest
@testable import KouenApp
@testable import KouenCore

@MainActor
final class ExternalSessionsModelTests: XCTestCase {
    private var dir: URL!
    private var sessions: URL { dir.appendingPathComponent("sessions") }
    private var launched: [DefaultTerminalLaunchRequest] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        launched = []
        for folder in ["sessions", "projects/-tmp"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func makeModel() -> ExternalSessionsModel {
        ExternalSessionsModel(
            store: ClaudeSessionOriginStore(fileURL: dir.appendingPathComponent("origins.json"),
                                            projectsDirectory: dir.appendingPathComponent("projects")),
            sessionsDirectory: sessions, kouenPIDs: { [] }, launch: { [unowned self] in launched.append($0) })
    }

    @discardableResult
    private func transcript(_ entrypoint: String) throws -> String {
        let id = UUID().uuidString.lowercased()
        let url = dir.appendingPathComponent("projects/-tmp/\(id).jsonl")
        try #"{"type":"user","entrypoint":"\#(entrypoint)","cwd":"\#(dir.path)","timestamp":"2026-12-27T00:00:00Z","message":{"role":"user","content":"hi"}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: url.path)
        return id
    }

    /// The test process stands in for a Claude process that is still running.
    private func markLive(_ id: String) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        try #"{"pid":\#(pid),"sessionId":"\#(id)","entrypoint":"claude-desktop"}"#
            .write(to: sessions.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
    }

    private func record(_ id: String, tag: String?) -> AgentSessionRecord {
        AgentSessionRecord(id: id, agentKind: .claudeCode, title: "t", projectPath: dir.path, projectName: "p", messageCount: 1,
                           updatedAt: Date().addingTimeInterval(-600), firstPrompt: "", transcriptPath: "/x", worktreeAvailable: true,
                           surfaceTag: tag)
    }

    // TC-0913. The fallback timer is an hour, so only the file event can deliver the new row.
    func testNewSessionFileUpdatesRowsWithoutHistoryShowing() async throws {
        let model = makeModel()
        model.start(fallback: .seconds(3600), pause: .milliseconds(20))
        defer { model.stop() }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(model.rows, [])
        let id = try transcript("claude-desktop")
        try markLive(id)
        for _ in 0..<100 where model.rows.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.rows.map(\.id), [id])
        XCTAssertEqual(model.rows.first?.plan, .copy)
    }

    // TC-0914
    func testDoubleClickOpensOneTab() async throws {
        let id = try transcript("remote-control")
        let model = makeModel()
        await model.refresh()
        let session = try XCTUnwrap(model.rows.first?.session)
        async let first: Void = model.open(session)
        async let second: Void = model.open(session)
        _ = await (first, second)
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.cwd, dir.path)
        XCTAssertEqual(launched.first?.command?.contains("--resume \(id)"), true)
        XCTAssertEqual(launched.first?.command?.contains("--fork-session"), false)
        XCTAssertEqual(model.rows, [])
    }

    // TC-0907: the session went live after the row was drawn as "Open".
    func testSessionThatWentLiveElsewhereOpensAsACopy() async throws {
        let id = try transcript("claude-desktop")
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.rows.first?.plan, .resume)
        try markLive(id)
        await model.open(try XCTUnwrap(model.rows.first?.session))
        XCTAssertEqual(launched.first?.command?.contains("--fork-session --session-id"), true)
    }

    func testHistoryResumeFollowsTheSameRuleAndCanRepeat() async throws {
        let id = try transcript("claude-desktop")
        try markLive(id)
        let model = makeModel()
        for _ in 0..<2 {
            let handled = await model.resumeFromHistory(record(id, tag: "Desktop"))
            XCTAssertTrue(handled)
        }
        XCTAssertEqual(launched.map { $0.command?.contains("--fork-session") }, [true, true])
        for tag in [nil, "Kouen", "2.0"] {
            let handled = await model.resumeFromHistory(record(id, tag: tag))
            XCTAssertFalse(handled)
        }
        XCTAssertEqual(launched.count, 2)
    }
}
