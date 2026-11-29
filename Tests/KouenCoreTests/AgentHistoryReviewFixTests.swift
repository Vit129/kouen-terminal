import Foundation
@testable import KouenCore
import XCTest
#if canImport(SQLite3)
import SQLite3
#endif

final class AgentHistoryReviewFixTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func test_TS_2902_BE_UT_SourceDirectoriesExcludeCodexRootAndLogs() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = AgentHistoryScanner.sourceDirectories
        XCTAssertFalse(dirs.contains(home + "/.codex"), "watching ~/.codex root wakes the scanner on sqlite WAL and log writes")
        XCTAssertTrue(dirs.contains(home + "/.codex/sessions"))
        XCTAssertTrue(dirs.contains(home + "/.codex/archived_sessions"))
        XCTAssertTrue(dirs.contains(home + "/.claude/projects"))
        XCTAssertTrue(dirs.allSatisfy { !$0.hasSuffix("/logs") })
    }

    func test_TS_2903_BE_UT_CopilotDirectoryEventsOnlyCountForSessionStore() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertTrue(AgentHistoryScanner.isRelevantSourceEvent(path: home + "/.copilot/session-store.db"))
        XCTAssertTrue(AgentHistoryScanner.isRelevantSourceEvent(path: home + "/.copilot/session-store.db-wal"))
        XCTAssertFalse(AgentHistoryScanner.isRelevantSourceEvent(path: home + "/.copilot/logs/process-1.log"))
        XCTAssertFalse(AgentHistoryScanner.isRelevantSourceEvent(path: home + "/.copilot/history-session-state/x.json"))
        XCTAssertTrue(AgentHistoryScanner.isRelevantSourceEvent(path: home + "/.codex/sessions/2026/rollout-a.jsonl"))
    }

    func test_TS_2904_BE_UT_ClaudeTurnWithoutCwdHasNoProjectPath() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("no-cwd.jsonl")
        let rows = [
            #"{"message":{"role":"user","content":"hello without cwd"}}"#,
            #"{"message":{"role":"assistant","content":"reply without cwd"}}"#,
        ]
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: file)
        let scanner = AgentHistoryScanner(ftsIndex: AgentHistoryFTSIndex(dbPath: ":memory:"))
        let parsed = await scanner.parseClaudeTranscript(fileURL: file)
        let record = try XCTUnwrap(parsed)
        XCTAssertFalse(record.latestTurns.isEmpty)
        XCTAssertTrue(record.latestTurns.allSatisfy { $0.projectPath == nil },
                      "a fake home path would show a bogus project header")
    }

    func test_TS_2905_BE_UT_CodexTurnWithoutCwdHasNoProjectPath() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout-nocwd.jsonl")
        let rows = [
            #"{"type":"message","role":"user","content":"hello without cwd"}"#,
            #"{"type":"message","role":"assistant","content":"reply without cwd"}"#,
        ]
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: file)
        let record = try XCTUnwrap(AgentHistoryScanner.parseCodexTranscript(fileURL: file))
        XCTAssertFalse(record.latestTurns.isEmpty)
        XCTAssertTrue(record.latestTurns.allSatisfy { $0.projectPath == nil })
    }

    #if canImport(SQLite3)
    /// Newest sessions stay readable; every page holding the oldest ones is zeroed, so the
    /// session scan fails mid-loop with SQLITE_CORRUPT after already yielding rows.
    func test_TS_2906_BE_IT_CopilotMidReadFailureLeavesFTSIndexUntouched() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("session-store.db")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        let pad = String(repeating: "p", count: 1500)
        var sql = """
        PRAGMA page_size=4096;
        CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, repository TEXT, host_type TEXT, branch TEXT, summary TEXT, updated_at TEXT);
        CREATE TABLE turns (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, turn_index INTEGER, user_message TEXT, assistant_response TEXT);
        CREATE INDEX sessions_updated ON sessions(updated_at);
        """
        for i in 0..<12 {
            sql += "INSERT INTO sessions VALUES ('old-\(i)','/r','r',NULL,'main','ZZOLDMARK \(pad)','2026-01-01T10:00:\(String(format: "%02d", i))Z');"
        }
        for i in 0..<4 {
            sql += "INSERT INTO sessions VALUES ('new-\(i)','/r','r',NULL,'main','newfreshterm \(pad)\(pad)','2026-06-01T10:00:\(String(format: "%02d", i))Z');"
        }
        for id in ["old-0", "old-11", "new-0", "new-3"] {
            sql += "INSERT INTO turns (session_id, turn_index, user_message, assistant_response) VALUES ('\(id)',1,'hi \(id)','ok');"
        }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        var bytes = try Data(contentsOf: url)
        let pageSize = 4096
        let marker = Data("ZZOLDMARK".utf8)
        var zeroed = 0
        for page in 1..<(bytes.count / pageSize) {
            let range = (page * pageSize)..<((page + 1) * pageSize)
            if bytes.subdata(in: range).range(of: marker) != nil {
                bytes.replaceSubrange(range, with: Data(count: pageSize))
                zeroed += 1
            }
        }
        XCTAssertGreaterThan(zeroed, 0)
        try bytes.write(to: url)

        let index = AgentHistoryFTSIndex(dbPath: ":memory:")
        let result = AgentHistoryScanner.readCopilotSessions(dbPath: url.path, ftsIndex: index)
        XCTAssertTrue(result.isEmpty, "a failed read must report no records")
        XCTAssertTrue(index.search(query: "newfreshterm").isEmpty, "rows read before the failure must not reach the index")
        XCTAssertTrue(index.search(query: "hi new-0").isEmpty)
    }
    #endif
}
