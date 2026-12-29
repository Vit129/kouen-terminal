#if canImport(SQLite3)
import Foundation
import SQLite3
import XCTest
@testable import KouenCore

final class AgentStoreReaderTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("store reader \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// The state an agent leaves behind when it quits: WAL mode, but no -wal or -shm file.
    func testReadsAStoreWhoseAgentHasQuit() throws {
        let path = folder.appendingPathComponent("store.db").path
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "PRAGMA journal_mode = WAL; CREATE TABLE t (x); INSERT INTO t VALUES (7);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        try? FileManager.default.removeItem(atPath: path + "-wal")
        try? FileManager.default.removeItem(atPath: path + "-shm")

        let db = try XCTUnwrap(AgentStoreReader.open(path))
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT x FROM t;", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 7)
        sqlite3_finalize(stmt)
        XCTAssertNotEqual(sqlite3_exec(db, "INSERT INTO t VALUES (8);", nil, nil, nil), SQLITE_OK, "another agent's store is never written")
        XCTAssertNil(AgentStoreReader.open(folder.appendingPathComponent("missing.db").path))
    }

    /// Version 5 rebuilds the search text. The list itself must survive: some sessions exist only there.
    func testUpgradeFromVersion4KeepsTheSessionList() throws {
        let path = folder.appendingPathComponent("index.sqlite").path
        let record = AgentSessionRecord(id: "kept", agentKind: .copilot, title: "t", projectPath: "/tmp/p", projectName: "p", messageCount: 3,
                                        updatedAt: Date(), firstPrompt: "p", transcriptPath: "/tmp/gone.db", worktreeAvailable: false)
        do { AgentHistoryFTSIndex(dbPath: path).saveRecord(record, mtime: Date(), fileSize: 1) }
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "PRAGMA user_version = 4;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        let upgraded = AgentHistoryFTSIndex(dbPath: path)
        XCTAssertEqual(upgraded.loadCachedEntries().map(\.record.id), ["kept"])
        XCTAssertTrue(upgraded.needsReindex(sessionID: "kept", mtime: Date(), fileSize: 1))
    }
}
#endif
