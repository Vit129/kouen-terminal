import KouenIPC
import KouenSettings
import SQLite3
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

    private func makeModel(kouenPIDs: Set<Int32> = [], agyJobs: [PhoneJob] = [], focus: @escaping @MainActor (Int32) -> Void = { _ in }) -> ExternalSessionsModel {
        ExternalSessionsModel(
            store: ClaudeSessionOriginStore(fileURL: dir.appendingPathComponent("origins.json"),
                                            projectsDirectory: dir.appendingPathComponent("projects")),
            sessionsDirectory: sessions, kouenPIDs: { kouenPIDs }, agyJobs: { { agyJobs } }, launch: { [unowned self] in launched.append($0) },
            focusPane: focus)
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
    private func markLive(_ id: String, entrypoint: String = "claude-desktop") throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        try #"{"pid":\#(pid),"sessionId":"\#(id)","entrypoint":"\#(entrypoint)"}"#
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

    // Resume in the History list: the rule depends on what is running, not on the row's tag.
    func testHistoryResumeCopiesASessionThatIsLiveElsewhereWhateverItsTag() async throws {
        for (entrypoint, tag) in [("claude-desktop", "Desktop"), ("claude-desktop", nil), ("cli", "Kouen"), ("cli", nil)] {
            let id = try transcript(entrypoint)
            try markLive(id)
            launched = []
            let plan = await makeModel().resumeFromHistory(record(id, tag: tag))
            XCTAssertEqual(plan, .copy)
            XCTAssertEqual(launched.first?.command?.contains("--fork-session"), true, "\(entrypoint) \(tag ?? "no tag")")
        }
    }

    func testDoubleClickOnHistoryResumeStartsOneProcess() async throws {
        let id = try transcript("cli")
        let model = makeModel()
        for _ in 0..<2 { _ = await model.resumeFromHistory(record(id, tag: nil)) }
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.command?.contains("--fork-session"), false)
    }

    func testClickUsesTheTranscriptAsItIsNow() async throws {
        let id = try transcript("claude-desktop")
        let model = makeModel()
        await model.refresh()
        let session = try XCTUnwrap(model.rows.first?.session)
        let file = dir.appendingPathComponent("projects/-tmp/\(id).jsonl")
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        await model.open(session)
        XCTAssertEqual(launched.first?.command?.contains("--fork-session"), true)
    }

    func testSessionAlreadyOpenInKouenJumpsToItsPane() async throws {
        let id = try transcript("claude-desktop")
        try markLive(id, entrypoint: "cli")
        let pid = ProcessInfo.processInfo.processIdentifier
        var focused: [Int32] = []
        let model = makeModel(kouenPIDs: [pid]) { focused.append($0) }
        let plan = await model.resumeFromHistory(record(id, tag: "Desktop"))
        XCTAssertEqual(plan, .alreadyInKouen)
        XCTAssertEqual(focused, [pid])
        XCTAssertEqual(launched, [])
    }

    func testOtherSessionsKeepTheirOwnResume() async throws {
        let codex = AgentSessionRecord(id: UUID().uuidString, agentKind: .codex, title: "t", projectPath: dir.path, projectName: "p",
                                       messageCount: 1, updatedAt: Date(), firstPrompt: "", transcriptPath: "/x", worktreeAvailable: true)
        let cloud = record(UUID().uuidString, tag: nil).withLivePlacement(.cloud, status: nil)
        for other in [codex, cloud] {
            let plan = await makeModel().resumeFromHistory(other)
            XCTAssertNil(plan)
        }
        XCTAssertEqual(launched, [])
    }

    private func agyJob(folder: String) -> PhoneJob {
        PhoneJob(id: UUID().uuidString.lowercased(), agent: .antigravity, hostPID: nil, title: "Read the plan", projectPath: folder, isWorking: true, updatedAt: nil)
    }

    // [PJ-29][FE-UT]
    func testRefreshPublishesPhoneJobsOnce() async {
        let job = agyJob(folder: dir.path)
        let model = makeModel(agyJobs: [job])
        var published: [[PhoneJob]] = []
        model.onPhoneJobsChange = { published.append($0) }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(published, [[job]])
    }

    // [PJ-30][FE-UT] The phone may still use the original, so Claude gets a copy.
    func testContinueHereOpensACopyOfAClaudeJob() async throws {
        let id = try transcript("sdk-cli")
        try markLive(id, entrypoint: "sdk-cli")
        let job = PhoneJob(id: id, agent: .claudeCode, hostPID: 1, title: "t", projectPath: dir.path, isWorking: false, updatedAt: nil)
        let plan = await makeModel().continueHere(job)
        XCTAssertEqual(plan, .copy)
        let command = try XCTUnwrap(launched.first?.command)
        XCTAssertTrue(command.contains(id) && command.contains("--fork-session"), command)
        XCTAssertEqual(launched.first?.cwd, dir.path)
    }

    // [PJ-31][FE-UT]
    func testContinueHereOpensAnAgyConversationOnce() async throws {
        let job = agyJob(folder: dir.path), model = makeModel()
        await model.continueHere(job)
        await model.continueHere(job)
        XCTAssertEqual(launched.count, 1)
        XCTAssertTrue(try XCTUnwrap(launched.first?.command).contains("--conversation \(job.id)"))
    }

    // [PJ-32][FE-UT]
    func testContinueHereWithoutTheFolderOpensNothing() async {
        let plan = await makeModel().continueHere(agyJob(folder: "/none"))
        XCTAssertEqual(plan, .unavailable)
        XCTAssertEqual(launched, [])
    }

    // [PJ-36][FE-UT] A change in agy's folder refreshes immediately instead of waiting for the 60s fallback.
    func testStartWatchesAgyDirectoryForChanges() async throws {
        let agyDir = dir.appendingPathComponent("agy")
        try FileManager.default.createDirectory(at: agyDir, withIntermediateDirectories: true)
        let counter = LockCounter()
        let watched = ExternalSessionsModel(
            store: ClaudeSessionOriginStore(fileURL: dir.appendingPathComponent("origins.json"),
                                            projectsDirectory: dir.appendingPathComponent("projects")),
            sessionsDirectory: sessions,
            agyDirectory: agyDir,
            kouenPIDs: { [] },
            agyJobs: { { counter.increment(); return [] } },
            launch: { [unowned self] in launched.append($0) },
            focusPane: { _ in }
        )
        watched.start(fallback: .seconds(60), pause: .milliseconds(100))
        defer { watched.stop() }
        let startDeadline = Date().addingTimeInterval(3)
        while counter.value < 1 && Date() < startDeadline { try await Task.sleep(for: .milliseconds(50)) }
        let afterInitial = counter.value
        XCTAssertGreaterThanOrEqual(afterInitial, 1)
        try Data("x".utf8).write(to: agyDir.appendingPathComponent("conversation_summaries.db"))
        let deadline = Date().addingTimeInterval(3)
        while counter.value <= afterInitial && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(counter.value, afterInitial, "Expected agy directory change to trigger refresh before 60s fallback")
    }

    // [PJ-37][FE-IT] Opening a store in WAL mode touches its -shm file, which the watcher reports.
    func testReadingAgysStoreDoesNotCauseTheNextRead() async throws {
        let home = dir.appendingPathComponent("home"), base = home.appendingPathComponent(".gemini/antigravity-cli")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(base.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries (conversation_id text, title text, preview text, workspace_uris text,
            not_fully_idle numeric, last_modified_time datetime, non_top_level numeric, killed numeric);
            INSERT INTO conversation_summaries VALUES ('\(id)','Read','','["file:///work"]',0,
            strftime('%Y-%m-%d %H:%M:%f','now') || '+00:00',0,0);
            """, nil, nil, nil), SQLITE_OK)
        var conversation: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("\(id).db").path, &conversation), SQLITE_OK)
        defer { sqlite3_close(conversation) }
        XCTAssertEqual(sqlite3_exec(conversation, """
            PRAGMA journal_mode=WAL; CREATE TABLE trajectory_meta (source integer); INSERT INTO trajectory_meta VALUES (18);
            """, nil, nil, nil), SQLITE_OK)
        // As agy leaves them: the -wal and -shm files stay, and nothing has the store open.
        for end in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(at: dir.appendingPathComponent("\(id).db\(end)"),
                                             to: base.appendingPathComponent("conversations/\(id).db\(end)"))
        }
        XCTAssertEqual(AntigravityPhoneJobs.read(home: home).map(\.id), [id])
        let counter = LockCounter()
        let watched = ExternalSessionsModel(
            store: ClaudeSessionOriginStore(fileURL: dir.appendingPathComponent("origins.json"),
                                            projectsDirectory: dir.appendingPathComponent("projects")),
            sessionsDirectory: sessions, agyDirectory: base, kouenPIDs: { [] },
            agyJobs: { { counter.increment(); return AntigravityPhoneJobs.read(home: home) } }
        )
        watched.start(fallback: .seconds(60), pause: .milliseconds(50))
        defer { watched.stop() }
        try await Task.sleep(for: .seconds(2))
        let settled = counter.value
        try await Task.sleep(for: .seconds(3))
        XCTAssertLessThanOrEqual(counter.value - settled, 1, "reads: \(counter.value)")
    }
}

private final class LockCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
