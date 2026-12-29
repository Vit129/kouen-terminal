import Foundation
import XCTest
@testable import KouenCore
#if canImport(SQLite3)
import SQLite3
#endif

final class AgentHistoryStorageLimitsTests: XCTestCase {
    func test_TS_8900_BE_UT_SpoolRefusesOverBudgetAndReleasesCapacity() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let directory = try AgentHistoryTranscriptSpool.prepareDirectory(in: temp)
        let budget = AgentHistoryTranscriptSpool.Budget(perSpool: 5, total: 8)
        var first: AgentHistoryTranscriptSpool? = try AgentHistoryTranscriptSpool(budget: budget, directory: directory)
        let second = try AgentHistoryTranscriptSpool(budget: budget, directory: directory)
        try first?.append("éabc")
        XCTAssertThrowsError(try first?.append("x"))
        try second.append("abc")
        XCTAssertThrowsError(try second.append("d"))

        first = nil
        try second.append("d")
        var chunks: [String] = []
        try second.forEachChunk { chunks.append($0) }
        XCTAssertEqual(chunks, ["abcd"])
    }

    func test_TS_8901_BE_IT_SweepStaysInsideDedicatedDirectory() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let directory = try AgentHistoryTranscriptSpool.prepareDirectory(in: temp)
        let old = Date(timeIntervalSince1970: 100)
        let name = "kouen-history-\(UUID().uuidString).spool"
        let stale = directory.appendingPathComponent(name)
        let outside = temp.appendingPathComponent(name)
        let symlink = directory.appendingPathComponent("kouen-history-\(UUID().uuidString).spool")
        let fresh = directory.appendingPathComponent("kouen-history-\(UUID().uuidString).spool")
        let live = try AgentHistoryTranscriptSpool(
            budget: .init(perSpool: 5, total: 5), directory: directory
        )
        let liveName = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let livePath = directory.appendingPathComponent(liveName)
        for url in [stale, outside, fresh] { try Data([1]).write(to: url) }
        for url in [stale, outside, livePath] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)

        AgentHistoryTranscriptSpool.sweepStale(in: temp, directory: temp, olderThan: Date())
        XCTAssertEqual(try Data(contentsOf: outside), Data([1]))
        AgentHistoryTranscriptSpool.sweepStale(in: temp, directory: directory, olderThan: old.addingTimeInterval(1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        for url in [outside, symlink, fresh, livePath] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.path)
        }
        withExtendedLifetime(live) {}
    }

    #if canImport(SQLite3)
    func test_TS_8902_BE_IT_FTSPrunesOldestBeforeNewerEntries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite").path
        func index(_ id: String, time: Double, using index: AgentHistoryFTSIndex) {
            let payload = String(repeating: "\(id) ", count: 10_000)
            index.indexSession(
                sessionID: id, title: id, firstPrompt: "", fullTranscript: payload,
                gitBranch: nil, repoName: "", agentName: "", filesEdited: "", toolsCalled: "",
                transcriptPath: "/fixture/\(id)", mtime: Date(timeIntervalSince1970: time), fileSize: payload.utf8.count
            )
        }
        do {
            let seed = AgentHistoryFTSIndex(dbPath: path)
            index("newest", time: 30, using: seed)
            index("oldest", time: 10, using: seed)
            index("middle", time: 20, using: seed)
            XCTAssertEqual(Set(seed.search(query: "newest middle oldest").keys), ["oldest", "middle", "newest"])
        }
        let databaseURL = URL(fileURLWithPath: path)
        let seededSize = try Data(contentsOf: databaseURL).count
        // Force eviction with this SQLite build's actual page and schema overhead.
        let limit = seededSize - 1
        let bounded = AgentHistoryFTSIndex(dbPath: path, maximumIndexBytes: limit)
        XCTAssertEqual(Set(bounded.search(query: "newest middle oldest").keys), ["middle", "newest"])
        index("staler", time: 5, using: bounded)
        XCTAssertEqual(Set(bounded.search(query: "newest middle staler").keys), ["middle", "newest"])
        XCTAssertTrue(bounded.needsReindex(sessionID: "oldest", mtime: Date(timeIntervalSince1970: 10), fileSize: 70_000))
        XCTAssertLessThanOrEqual(try Data(contentsOf: databaseURL).count, limit)
    }

    func test_TS_8903_BE_IT_AutoVacuumIncrementalSwitchesExistingDBAndReclaimsFreePages() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.sqlite").path

        // Seed a legacy DB with auto_vacuum = NONE and free pages from deleted rows.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &rawDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, "PRAGMA auto_vacuum = NONE; CREATE TABLE pad(x TEXT);", nil, nil, nil), SQLITE_OK)
        let bigPad = String(repeating: "z", count: 200_000)
        XCTAssertEqual(sqlite3_exec(rawDB, "INSERT INTO pad VALUES ('\(bigPad)'); DELETE FROM pad;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        func pragmaInt(_ sql: String) -> Int32 {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return sqlite3_column_int(stmt, 0)
        }

        XCTAssertEqual(pragmaInt("PRAGMA auto_vacuum;"), 0)
        XCTAssertGreaterThan(pragmaInt("PRAGMA freelist_count;"), 0)

        // Opening with AgentHistoryFTSIndex switches to INCREMENTAL (2) via one-time VACUUM.
        let index = AgentHistoryFTSIndex(dbPath: path)
        XCTAssertEqual(pragmaInt("PRAGMA auto_vacuum;"), 2)
        XCTAssertEqual(pragmaInt("PRAGMA freelist_count;"), 0)

        let payload = String(repeating: "vacuumneedle ", count: 15_000)
        index.indexSession(
            sessionID: "s1", title: "s1", firstPrompt: "hi", fullTranscript: payload,
            gitBranch: nil, repoName: "repo", agentName: "Claude Code",
            filesEdited: "", toolsCalled: "", transcriptPath: "/fixture/s1",
            mtime: Date(), fileSize: payload.utf8.count
        )
        let pageCountBeforeDelete = pragmaInt("PRAGMA page_count;")
        index.deleteSession(sessionID: "s1")
        index.incrementalVacuum()
        let pageCountAfterVacuum = pragmaInt("PRAGMA page_count;")
        XCTAssertEqual(pragmaInt("PRAGMA freelist_count;"), 0)
        XCTAssertLessThan(pageCountAfterVacuum, pageCountBeforeDelete)
    }

    func test_TS_8904_BE_IT_OlderSessionsIndexOnlyFirstPromptAndLatestTurns() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("capped.sqlite").path
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

        let index = AgentHistoryFTSIndex(
            dbPath: path,
            maximumIndexBytes: 64 * 1024 * 1024,
            fullTranscriptMaxAge: 14 * 86_400,
            retentionMaxAge: 90 * 86_400,
            now: { fixedNow }
        )

        let recentDate = fixedNow.addingTimeInterval(-3 * 86_400)
        let olderDate = fixedNow.addingTimeInterval(-30 * 86_400)

        index.indexSessionsBatch([
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: "recent",
                transcriptPath: "/fixture/recent.jsonl",
                mtime: recentDate,
                fileSize: 100,
                title: "Recent Session",
                firstPrompt: "recentFirstToken",
                latestTurnsText: "recentLatestToken",
                fullTranscript: "recentFirstToken recentMiddleToken recentLatestToken",
                repoName: "repo",
                agentName: "Claude Code"
            ),
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: "older",
                transcriptPath: "/fixture/older.jsonl",
                mtime: olderDate,
                fileSize: 100,
                title: "Older Session",
                firstPrompt: "olderFirstToken",
                latestTurnsText: "olderLatestToken",
                fullTranscript: "olderFirstToken olderMiddleOnlyToken olderLatestToken",
                repoName: "repo",
                agentName: "Claude Code"
            )
        ])

        XCTAssertEqual(Set(index.search(query: "recentFirstToken").keys), ["recent"])
        XCTAssertEqual(Set(index.search(query: "recentMiddleToken").keys), ["recent"])
        XCTAssertEqual(Set(index.search(query: "recentLatestToken").keys), ["recent"])

        XCTAssertEqual(Set(index.search(query: "olderFirstToken").keys), ["older"])
        XCTAssertEqual(Set(index.search(query: "olderLatestToken").keys), ["older"])
        XCTAssertTrue(index.search(query: "olderMiddleOnlyToken").isEmpty)
    }

    func test_TS_8905_BE_IT_RetentionDeletesOldFTSRowsWhileKeepingSessionRecords() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("retention.sqlite").path
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

        let index = AgentHistoryFTSIndex(
            dbPath: path,
            maximumIndexBytes: 64 * 1024 * 1024,
            fullTranscriptMaxAge: 14 * 86_400,
            retentionMaxAge: 90 * 86_400,
            now: { fixedNow }
        )

        let recentDate = fixedNow.addingTimeInterval(-5 * 86_400)
        let expiredDate = fixedNow.addingTimeInterval(-95 * 86_400)

        func makeRecord(id: String, date: Date) -> AgentSessionRecord {
            AgentSessionRecord(
                id: id,
                agentKind: .claudeCode,
                title: "Title \(id)",
                projectPath: "/tmp/repo",
                projectName: "repo",
                messageCount: 2,
                updatedAt: date,
                firstPrompt: "prompt \(id)",
                latestTurns: [AgentHistoryTurn(role: "YOU", content: "hello")],
                transcriptPath: "/fixture/\(id).jsonl",
                worktreeAvailable: false
            )
        }

        index.saveRecordsBatch([
            (record: makeRecord(id: "recent", date: recentDate), mtime: recentDate, fileSize: 100),
            (record: makeRecord(id: "expired", date: expiredDate), mtime: expiredDate, fileSize: 100)
        ])

        index.indexSessionsBatch([
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: "recent",
                transcriptPath: "/fixture/recent.jsonl",
                mtime: recentDate,
                fileSize: 100,
                title: "Recent",
                firstPrompt: "recentRetentionNeedle",
                fullTranscript: "recentRetentionNeedle",
                repoName: "repo",
                agentName: "Claude Code"
            ),
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: "expired",
                transcriptPath: "/fixture/expired.jsonl",
                mtime: expiredDate,
                fileSize: 100,
                title: "Expired",
                firstPrompt: "expiredRetentionNeedle",
                fullTranscript: "expiredRetentionNeedle",
                repoName: "repo",
                agentName: "Claude Code"
            )
        ])

        // A session indexed while recent and met again when expired leaves nothing it was typed.
        func typed(at date: Date) -> AgentHistoryFTSIndex.SessionIndexItem {
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: "aged", transcriptPath: "/fixture/aged.jsonl", mtime: date, fileSize: 100, title: "Aged",
                firstPrompt: "agedNeedle", fullTranscript: "agedNeedle", repoName: "repo", agentName: "Claude Code"
            )
        }
        index.indexSessionsBatch([typed(at: recentDate)])
        XCTAssertNotNil(index.userTexts(ids: ["aged"])["aged"])
        index.indexSessionsBatch([typed(at: expiredDate)])
        XCTAssertNil(index.userTexts(ids: ["aged"])["aged"])

        // Metadata in session_records is preserved for both, while FTS only retains recent.
        let cachedIDs = Set(index.loadCachedEntries().map(\.record.id))
        XCTAssertEqual(cachedIDs, ["recent", "expired"])
        XCTAssertEqual(Set(index.search(query: "recentRetentionNeedle").keys), ["recent"])
        XCTAssertTrue(index.search(query: "expiredRetentionNeedle").isEmpty)

        // Advancing time past 90 days for "recent" prunes its FTS rows while keeping session_records.
        let pruned = index.pruneExpiredFTSRows(olderThanDays: 90, now: fixedNow.addingTimeInterval(90 * 86_400))
        XCTAssertEqual(pruned, 1)
        XCTAssertTrue(index.search(query: "recentRetentionNeedle").isEmpty)
        XCTAssertEqual(Set(index.loadCachedEntries().map(\.record.id)), ["recent", "expired"])
    }
    #endif

    func test_TS_8906_BE_IT_SpoolEnforcesDirectoryBudgetOldestFirst() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let directory = try AgentHistoryTranscriptSpool.prepareDirectory(in: temp)

        let oldest = directory.appendingPathComponent("kouen-history-\(UUID().uuidString).spool")
        let middle = directory.appendingPathComponent("kouen-history-\(UUID().uuidString).spool")
        let newest = directory.appendingPathComponent("kouen-history-\(UUID().uuidString).spool")

        for url in [oldest, middle, newest] {
            try Data(repeating: 0x41, count: 60).write(to: url)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: oldest.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: middle.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: newest.path)

        let live = try AgentHistoryTranscriptSpool(
            budget: .init(perSpool: 32, total: 64),
            directory: directory,
            maxDirectoryBytes: 120
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: middle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
        withExtendedLifetime(live) {}
    }

    func testReadVSCodeStorageSessionsSkipsOversizedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vscode-cap-\(UUID().uuidString)")
        let wsDir = dir.appendingPathComponent("ws-1")
        let chatDir = wsDir.appendingPathComponent("chatSessions")
        try FileManager.default.createDirectory(at: chatDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionJSON = """
        {"sessionId":"s1","requests":[{"message":{"text":"hello"},"response":[{"value":"world"}]}]}
        """
        let smallFile = chatDir.appendingPathComponent("small.json")
        let largeFile = chatDir.appendingPathComponent("large.json")
        try sessionJSON.write(to: smallFile, atomically: true, encoding: .utf8)
        let padding = String(repeating: "a", count: 500)
        try "{\"sessionId\":\"s2\",\"requests\":[{\"message\":{\"text\":\"\(padding)\"},\"response\":[{\"value\":\"ok\"}]}]}".write(to: largeFile, atomically: true, encoding: .utf8)

        var cache: [String: AgentHistoryScanner.FileCacheEntry] = [:]
        var empty: [String: AgentHistoryScanner.FileStamp] = [:]
        let records = AgentHistoryScanner.readVSCodeStorageSessions(
            storageDirs: [dir],
            fileCache: &cache,
            nothingToRead: &empty,
            maxSessionBytes: 200
        )
        XCTAssertEqual(records.count, 1, "oversized VS Code chat session file must be skipped")
        XCTAssertEqual(records.first?.firstPrompt, "hello")
    }

    /// Every opening of the search window scans; it must not read chats that did not change.
    func test_VSCodeChatsThatDidNotChangeAreNotReadAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let chats = dir.appendingPathComponent("ws1/chatSessions")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = AgentHistoryFTSIndex(dbPath: dir.appendingPathComponent("index.sqlite").path)
        let written = Date(timeIntervalSince1970: 1_798_000_000)
        func write(_ name: String, _ text: String) throws {
            let file = chats.appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file.path)
        }
        func chat(_ word: String) -> String {
            #"{"sessionId":"s1","lastMessageDate":1797000000000,"requests":[{"message":{"text":"\#(word)"},"response":[]}]}"#
        }
        let noRequests = #"{"sessionId":"s2","requests":[]}"#
        var cache: [String: AgentHistoryScanner.FileCacheEntry] = [:]
        var empty: [String: AgentHistoryScanner.FileStamp] = [:]
        func scan() -> [String] {
            AgentHistoryScanner.readVSCodeStorageSessions(
                storageDirs: [dir], ftsIndex: index, fileCache: &cache, nothingToRead: &empty
            ).map(\.firstPrompt)
        }
        try write("used.json", chat("first"))
        try write("empty.json", noRequests)
        XCTAssertEqual(scan(), ["first"])
        XCTAssertEqual(empty.count, 1)

        // Same size and time: reading it again would show the other word.
        try write("used.json", chat("other"))
        XCTAssertEqual(scan(), ["first"])

        try write("used.json", chat("longer"))
        try write("empty.json", chat("now used").replacingOccurrences(of: "s1", with: "s2"))
        XCTAssertEqual(Set(scan()), ["longer", "now used"])
    }

    func test_AntigravityFoldersWithoutATranscriptAreWalkedOnce() throws {
        let session = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = session.appendingPathComponent("artifacts/deep")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: session) }
        var known: [String: AgentHistoryScanner.FileStamp] = [:]
        func transcript() -> String? {
            AgentHistoryScanner.antigravityTranscript(in: session, nothingToRead: &known)?.lastPathComponent
        }
        XCTAssertNil(transcript())
        let unusual = nested.appendingPathComponent("transcript.jsonl")
        try Data().write(to: unusual)
        XCTAssertNil(transcript(), "the folder itself did not change, so it is not walked again")
        known = [:]
        XCTAssertNotNil(transcript(), "another place is still found")
        try FileManager.default.removeItem(at: unusual)

        XCTAssertNil(transcript())
        let logs = session.appendingPathComponent(".system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data().write(to: logs.appendingPathComponent("transcript.jsonl"))
        XCTAssertNotNil(transcript(), "the usual place is looked at every time")
    }
}
