import Foundation
import KouenIPC
#if canImport(os)
import os
#endif
#if canImport(SQLite3)
import SQLite3
#endif

/// Extracted transcript content for full-text indexing.
public struct ExtractedTranscriptContent: Sendable, Equatable {
    public let fullTranscript: String
    public let filesEdited: String
    public let toolsCalled: String

    public init(fullTranscript: String = "", filesEdited: String = "", toolsCalled: String = "") {
        self.fullTranscript = fullTranscript
        self.filesEdited = filesEdited
        self.toolsCalled = toolsCalled
    }
}

/// A search hit from the SQLite FTS5 index.
/// Note: Typo tolerance is evaluated on light fields by SearchMatcher; the FTS index
/// performs fast token-prefix full-text searching over transcripts without loading them into memory.
public struct AgentHistoryFTSMatch: Sendable, Equatable {
    public let sessionID: String
    public let snippet: String
    public let rank: Double
    public let filesEdited: String
    public let toolsCalled: String

    public init(
        sessionID: String,
        snippet: String = "",
        rank: Double = 0.0,
        filesEdited: String = "",
        toolsCalled: String = ""
    ) {
        self.sessionID = sessionID
        self.snippet = snippet
        self.rank = rank
        self.filesEdited = filesEdited
        self.toolsCalled = toolsCalled
    }
}

/// A cached session record entry retrieved from the SQLite index.
public struct CachedSessionEntry: Sendable {
    public let record: AgentSessionRecord
    public let mtime: Date
    public let fileSize: Int
    public let transcriptPath: String

    public init(record: AgentSessionRecord, mtime: Date, fileSize: Int, transcriptPath: String? = nil) {
        self.record = record
        self.mtime = mtime
        self.fileSize = fileSize
        self.transcriptPath = transcriptPath ?? record.transcriptPath
    }
}

/// SQLite FTS5 full-text search index for agent sessions.
/// Manages indexing session metadata, transcripts, edited files, and tool names.
public final class AgentHistoryFTSIndex: @unchecked Sendable {
    public static let defaultFullTranscriptMaxAgeDays = 14
    public static let defaultRetentionDays = 90

    public static let shared: AgentHistoryFTSIndex = {
        AgentHistoryTranscriptSpool.sweepAtStartup()
        return AgentHistoryFTSIndex(
            dbPath: KouenPaths.applicationSupport.appendingPathComponent("agent_history_fts.sqlite").path,
            maximumIndexBytes: 512 * 1024 * 1024,
            fullTranscriptMaxAge: TimeInterval(defaultFullTranscriptMaxAgeDays) * 86_400,
            retentionMaxAge: TimeInterval(defaultRetentionDays) * 86_400
        )
    }()
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.vit129.kouen", category: "history")
    #endif

    /// Bump whenever extraction changes (not just the schema): cached records of unchanged
    /// transcripts are otherwise served as-is forever. 4 = usage_json column,
    /// 5 = session_user_fts.
    public static let schemaVersion: Int32 = 5

    private let dbPath: String
    private let maximumIndexBytes: Int
    private let fullTranscriptMaxAge: TimeInterval?
    private let retentionMaxAge: TimeInterval?
    private let nowProvider: @Sendable () -> Date
    private let maintenanceQueue = DispatchQueue(label: "com.vit129.kouen.fts-maintenance", qos: .utility)
    private var incrementalVacuumScheduled = false
    #if canImport(SQLite3)
    /// Guarded by `lock`; internal only for the extension files of this type.
    var db: OpaquePointer?
    #endif
    let lock = NSLock()

    public convenience init(dbPath: String = KouenPaths.applicationSupport.appendingPathComponent("agent_history_fts.sqlite").path) {
        self.init(dbPath: dbPath, maximumIndexBytes: 512 * 1024 * 1024)
    }

    init(
        dbPath: String,
        maximumIndexBytes: Int,
        fullTranscriptMaxAge: TimeInterval? = nil,
        retentionMaxAge: TimeInterval? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        precondition(maximumIndexBytes > 0)
        self.dbPath = dbPath
        self.maximumIndexBytes = maximumIndexBytes
        self.fullTranscriptMaxAge = fullTranscriptMaxAge
        self.retentionMaxAge = retentionMaxAge
        self.nowProvider = now
        #if canImport(SQLite3)
        openDatabase()
        #endif
    }

    deinit {
        #if canImport(SQLite3)
        lock.lock()
        if let db {
            sqlite3_close(db)
        }
        lock.unlock()
        #endif
    }

    #if canImport(SQLite3)
    private func logStepFailure(_ stepResult: Int32, context: String) {
        let errMsg = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown error"
        #if canImport(os)
        Self.logger.error("\(context, privacy: .public) failed with code \(stepResult): \(errMsg, privacy: .public)")
        #else
        print("[AgentHistoryFTSIndex] \(context) failed with code \(stepResult): \(errMsg)")
        #endif
    }

    /// Runs a statement, logging (not ignoring) any failure. Returns false on failure.
    @discardableResult
    private func exec(_ sql: String, context: String) -> Bool {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        if rc != SQLITE_OK { logStepFailure(rc, context: context) }
        return rc == SQLITE_OK
    }

    /// Wraps `body` in a transaction; rolls back if the body or COMMIT fails. Caller holds `lock`.
    private func inTransaction(_ context: String, _ body: () throws -> Void) {
        guard exec("BEGIN TRANSACTION;", context: "\(context) BEGIN") else { return }
        do {
            try body()
        } catch {
            logStepFailure(SQLITE_ERROR, context: "\(context): \(error.localizedDescription)")
            exec("ROLLBACK;", context: "\(context) ROLLBACK")
            return
        }
        if !exec("COMMIT;", context: "\(context) COMMIT") {
            exec("ROLLBACK;", context: "\(context) ROLLBACK")
        }
    }

    /// Deletes `id`'s rows from each of `tables` (all keyed by session_id). Caller holds `lock`.
    private func deleteRows(_ ids: some Sequence<String>, from tables: [String], context: String) throws {
        for table in tables {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE session_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                logStepFailure(SQLITE_ERROR, context: "prepare \(context) \(table)")
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_finalize(stmt) }
            for id in ids {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                let rc = sqlite3_step(stmt)
                if rc != SQLITE_DONE {
                    logStepFailure(rc, context: "\(context) \(table)")
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }

    private static let sessionTables = ["session_records", "session_fts", userTextTable, "session_index_meta", "session_fts_cursor"]

    private func openDatabase() {
        lock.lock()
        defer { lock.unlock() }

        if dbPath != ":memory:" {
            try? KouenPaths.ensureDirectories()
        }

        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            logStepFailure(SQLITE_CANTOPEN, context: "open \(dbPath)")
            sqlite3_close(db)  // sqlite3_open allocates a handle even on failure
            db = nil
            return
        }

        exec("PRAGMA journal_mode = WAL;", context: "enable WAL")
        exec("PRAGMA synchronous = NORMAL;", context: "set synchronous normal")
        exec("PRAGMA busy_timeout = 2000;", context: "set busy timeout")

        var autoVacuumMode: Int32 = 0
        var avStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA auto_vacuum;", -1, &avStmt, nil) == SQLITE_OK {
            if sqlite3_step(avStmt) == SQLITE_ROW {
                autoVacuumMode = sqlite3_column_int(avStmt, 0)
            }
            sqlite3_finalize(avStmt)
        }
        if autoVacuumMode != 2 {
            exec("PRAGMA auto_vacuum = INCREMENTAL;", context: "enable incremental auto_vacuum")
            if dbPath != ":memory:" {
                // Switching an existing DB to INCREMENTAL only takes effect after VACUUM.
                exec("VACUUM;", context: "vacuum to apply incremental auto_vacuum")
            }
        }

        // Schema version check and migration
        var versionStmt: OpaquePointer?
        var currentVersion: Int32 = 0
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &versionStmt, nil) == SQLITE_OK {
            if sqlite3_step(versionStmt) == SQLITE_ROW {
                currentVersion = sqlite3_column_int(versionStmt, 0)
            }
            sqlite3_finalize(versionStmt)
        }

        if currentVersion != Self.schemaVersion {
            // Drop the tables on version mismatch. Keeping session_index_meta would make
            // needsReindex() skip unchanged transcripts, so they'd vanish from the dropped records.
            // Version 4 has the same session_records. Its rows stay: a session whose agent has since
            // deleted or locked its own store exists nowhere else.
            if currentVersion != 4 {
                exec("DROP TABLE IF EXISTS session_records;", context: "migrate")
                exec("DROP INDEX IF EXISTS idx_session_records_updated_at;", context: "migrate")
            }
            exec("DROP TABLE IF EXISTS session_fts;", context: "migrate")
            exec("DROP TABLE IF EXISTS session_user_fts;", context: "migrate")
            exec("DROP TABLE IF EXISTS session_index_meta;", context: "migrate")
            exec("DROP TABLE IF EXISTS session_fts_cursor;", context: "migrate")
            exec("PRAGMA user_version = \(Self.schemaVersion);", context: "migrate")
        }

        let createMetaSQL = """
        CREATE TABLE IF NOT EXISTS session_index_meta (
            session_id TEXT PRIMARY KEY,
            transcript_path TEXT,
            mtime REAL,
            file_size INTEGER
        );
        """
        exec(createMetaSQL, context: "create session_index_meta")
        exec("CREATE INDEX IF NOT EXISTS idx_session_index_mtime ON session_index_meta(mtime, session_id);",
             context: "index session_index_meta mtime")
        exec("CREATE TABLE IF NOT EXISTS session_fts_cursor (session_id TEXT PRIMARY KEY, transcript_path TEXT NOT NULL, byte_offset INTEGER NOT NULL, digest TEXT NOT NULL);", context: "create session_fts_cursor")

        let createRecordsSQL = """
        CREATE TABLE IF NOT EXISTS session_records (
            session_id TEXT PRIMARY KEY,
            agent_kind TEXT NOT NULL,
            title TEXT NOT NULL,
            project_path TEXT NOT NULL,
            project_name TEXT NOT NULL,
            git_branch TEXT,
            model_name TEXT,
            message_count INTEGER NOT NULL,
            updated_at REAL NOT NULL,
            first_prompt TEXT NOT NULL,
            latest_turns_json TEXT NOT NULL,
            transcript_path TEXT NOT NULL,
            worktree_available INTEGER NOT NULL,
            placement TEXT NOT NULL,
            live_status TEXT,
            resume_command_override TEXT,
            surface_tag TEXT,
            mtime REAL NOT NULL,
            file_size INTEGER NOT NULL,
            usage_json TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_session_records_updated_at ON session_records(updated_at DESC);
        """
        exec(createRecordsSQL, context: "create session_records")

        let createFtsSQL = """
        CREATE VIRTUAL TABLE IF NOT EXISTS session_fts USING fts5(
            session_id UNINDEXED,
            title,
            first_prompt,
            full_transcript,
            git_branch,
            repo_name,
            agent,
            files_edited,
            tools_called,
            tokenize = 'unicode61'
        );
        """
        exec(createFtsSQL, context: "create session_fts")
        exec(Self.createUserTextSQL, context: "create session_user_fts")
        pruneExpiredFTSRowsLocked(maxAge: retentionMaxAge, now: nowProvider())
        enforceIndexBudgetLocked()
        scheduleIncrementalVacuumLocked()
    }

    private func isOlderThan(_ age: TimeInterval?, mtime: Date, referenceDate: Date) -> Bool {
        guard let age else { return false }
        return referenceDate.timeIntervalSince(mtime) > age
    }

    private func freelistPageCountLocked() -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA freelist_count;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func runIncrementalVacuumLocked(pages: Int = 0) {
        guard db != nil else { return }
        let hadFreePages = freelistPageCountLocked() > 0
        let sql = pages > 0 ? "PRAGMA incremental_vacuum(\(pages));" : "PRAGMA incremental_vacuum;"
        exec(sql, context: "incremental_vacuum")
        if hadFreePages, dbPath != ":memory:" {
            let result = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            if result != SQLITE_OK { logStepFailure(result, context: "truncate FTS WAL after incremental_vacuum") }
        }
    }

    private func scheduleIncrementalVacuumLocked() {
        guard db != nil, dbPath != ":memory:", freelistPageCountLocked() > 0 else { return }
        if !Thread.isMainThread {
            runIncrementalVacuumLocked()
            return
        }
        guard !incrementalVacuumScheduled else { return }
        incrementalVacuumScheduled = true
        maintenanceQueue.async { [weak self] in
            self?.performScheduledIncrementalVacuum()
        }
    }

    private func performScheduledIncrementalVacuum() {
        lock.lock()
        incrementalVacuumScheduled = false
        guard db != nil else {
            lock.unlock()
            return
        }
        if freelistPageCountLocked() > 0 {
            runIncrementalVacuumLocked()
        }
        lock.unlock()
    }

    /// Reclaims free pages using `PRAGMA incremental_vacuum`.
    public func incrementalVacuum(pages: Int = 0) {
        lock.lock()
        defer { lock.unlock() }
        runIncrementalVacuumLocked(pages: pages)
    }

    /// Deletes full-text rows for sessions older than `olderThanDays` (default: instance retention)
    /// while preserving `session_records` metadata and `session_index_meta`.
    @discardableResult
    public func pruneExpiredFTSRows(olderThanDays: Int? = nil, now: Date? = nil) -> Int {
        let maxAge = olderThanDays.map { TimeInterval($0) * 86_400 } ?? retentionMaxAge
        lock.lock()
        defer { lock.unlock() }
        let pruned = pruneExpiredFTSRowsLocked(maxAge: maxAge, now: now ?? nowProvider())
        if pruned > 0 {
            scheduleIncrementalVacuumLocked()
        }
        return pruned
    }

    @discardableResult
    private func pruneExpiredFTSRowsLocked(maxAge: TimeInterval?, now: Date) -> Int {
        guard let db, let maxAge else { return 0 }
        let cutoff = now.addingTimeInterval(-maxAge).timeIntervalSince1970
        let sql = """
        SELECT DISTINCT f.session_id
        FROM session_fts f
        LEFT JOIN session_records r ON r.session_id = f.session_id
        LEFT JOIN session_index_meta m ON m.session_id = f.session_id
        WHERE COALESCE(r.updated_at, m.mtime) IS NOT NULL
          AND COALESCE(r.updated_at, m.mtime) < ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_double(stmt, 1, cutoff)
        var expiredIDs: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idCStr = sqlite3_column_text(stmt, 0) {
                expiredIDs.append(String(cString: idCStr))
            }
        }
        sqlite3_finalize(stmt)
        guard !expiredIDs.isEmpty else { return 0 }

        inTransaction("pruneExpiredFTSRows") {
            try deleteRows(expiredIDs, from: ["session_fts", Self.userTextTable, "session_fts_cursor"], context: "prune expired FTS rows")
        }
        return expiredIDs.count
    }

    /// Use occupied SQLite pages to decide how much to evict, then reclaim the free pages
    /// on disk. Keep session_records so an evicted transcript still appears in History.
    private func enforceIndexBudgetLocked() {
        let sizeSQL = """
        SELECT page_count * page_size, (page_count - freelist_count) * page_size
        FROM pragma_page_count, pragma_freelist_count, pragma_page_size;
        """
        func databaseBytes() -> (allocated: Int64, occupied: Int64)? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sizeSQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1))
        }

        guard let size = databaseBytes(), size.allocated > maximumIndexBytes else { return }
        let oldestSQL = "SELECT session_id FROM session_index_meta ORDER BY mtime ASC, session_id ASC LIMIT 1;"
        func oldestSessionID() -> String? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, oldestSQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let id = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: id)
        }

        if size.occupied > maximumIndexBytes {
            inTransaction("enforce FTS budget") {
                while let size = databaseBytes(), size.occupied > maximumIndexBytes,
                      let id = oldestSessionID() {
                    try deleteRows([id], from: ["session_fts", Self.userTextTable, "session_index_meta", "session_fts_cursor"],
                                   context: "evict oldest FTS session")
                }
            }
        }

        if dbPath != ":memory:", let size = databaseBytes(), size.allocated > size.occupied {
            runIncrementalVacuumLocked()
            if let after = databaseBytes(), after.allocated > after.occupied {
                exec("VACUUM;", context: "reclaim evicted FTS pages")
            }
        }
        let result = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        if result != SQLITE_OK { logStepFailure(result, context: "truncate FTS WAL") }
    }

    func incrementalCursor(sessionID: String, path: String) -> AgentHistoryIncrementalFTS.Cursor? {
        lock.lock()
        defer { lock.unlock() }
        return incrementalCursorLocked(sessionID: sessionID, path: path)
    }

    private func incrementalCursorLocked(sessionID: String, path: String) -> AgentHistoryIncrementalFTS.Cursor? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT byte_offset, digest FROM session_fts_cursor WHERE session_id = ? AND transcript_path = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let digest = sqlite3_column_text(stmt, 1) else { return nil }
        return AgentHistoryIncrementalFTS.Cursor(offset: Int(sqlite3_column_int64(stmt, 0)), digest: String(cString: digest))
    }

    /// Checks if a session needs to be re-indexed based on mtime and file size.
    public func needsReindex(sessionID: String, mtime: Date, fileSize: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return true }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT mtime, file_size FROM session_index_meta WHERE session_id = ?", -1, &stmt, nil) == SQLITE_OK else { return true }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return true }
        return abs(sqlite3_column_double(stmt, 0) - mtime.timeIntervalSince1970) >= 0.001 || sqlite3_column_int64(stmt, 1) != Int64(fileSize)
    }

    /// Persists multiple agent session records and their file metadata in a single transaction
    /// reusing a prepared statement.
    public func saveRecordsBatch(_ entries: [(record: AgentSessionRecord, mtime: Date, fileSize: Int)]) {
        lock.lock()
        defer { lock.unlock() }
        guard let db, !entries.isEmpty else { return }

        let sql = """
        INSERT OR REPLACE INTO session_records (
            session_id, agent_kind, title, project_path, project_name,
            git_branch, model_name, message_count, updated_at, first_prompt,
            latest_turns_json, transcript_path, worktree_available, placement,
            live_status, resume_command_override, surface_tag, mtime, file_size, usage_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logStepFailure(SQLITE_ERROR, context: "prepare saveRecordsBatch")
            return
        }
        defer { sqlite3_finalize(stmt) }

        let encoder = JSONEncoder()
        inTransaction("saveRecordsBatch") {
            for entry in entries {
                let record = entry.record
                let turnsData = try? encoder.encode(record.latestTurns)
                let turnsJSON = turnsData.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                sqlite3_bind_text(stmt, 1, record.id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 2, record.agentKind.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 3, record.title, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 4, record.projectPath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 5, record.projectName, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                if let gitBranch = record.gitBranch {
                    sqlite3_bind_text(stmt, 6, gitBranch, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 6)
                }
                if let modelName = record.modelName {
                    sqlite3_bind_text(stmt, 7, modelName, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 7)
                }
                sqlite3_bind_int64(stmt, 8, Int64(record.messageCount))
                sqlite3_bind_double(stmt, 9, record.updatedAt.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 10, record.firstPrompt, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 11, turnsJSON, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(stmt, 12, record.transcriptPath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int(stmt, 13, record.worktreeAvailable ? 1 : 0)
                sqlite3_bind_text(stmt, 14, record.placement.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                if let liveStatus = record.liveStatus {
                    sqlite3_bind_text(stmt, 15, liveStatus, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 15)
                }
                if let resumeOverride = record.resumeCommandOverride {
                    sqlite3_bind_text(stmt, 16, resumeOverride, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 16)
                }
                if let surfaceTag = record.surfaceTag {
                    sqlite3_bind_text(stmt, 17, surfaceTag, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 17)
                }
                sqlite3_bind_double(stmt, 18, entry.mtime.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 19, Int64(entry.fileSize))
                if let usage = record.usage, let data = try? encoder.encode(usage), let str = String(data: data, encoding: .utf8) {
                    sqlite3_bind_text(stmt, 20, str, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } else {
                    sqlite3_bind_null(stmt, 20)
                }

                let stepRes = sqlite3_step(stmt)
                if stepRes != SQLITE_DONE {
                    logStepFailure(stepRes, context: "step saveRecordsBatch for session \(record.id)")
                }
            }
        }
    }

    /// Persists multiple cached session entries in a single transaction.
    public func saveRecordsBatch(_ entries: [CachedSessionEntry]) {
        saveRecordsBatch(entries.map { (record: $0.record, mtime: $0.mtime, fileSize: $0.fileSize) })
    }

    /// Persists an agent session record and its file metadata to SQLite.
    public func saveRecord(_ record: AgentSessionRecord, mtime: Date, fileSize: Int) {
        saveRecordsBatch([(record: record, mtime: mtime, fileSize: fileSize)])
    }

    /// Loads all cached session entries stored in SQLite.
    /// Returns entries ordered by updatedAt descending.
    public func loadCachedEntries() -> [CachedSessionEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        var entries: [CachedSessionEntry] = []
        let sql = """
        SELECT session_id, agent_kind, title, project_path, project_name,
               git_branch, model_name, message_count, updated_at, first_prompt,
               latest_turns_json, transcript_path, worktree_available, placement,
               live_status, resume_command_override, surface_tag, mtime, file_size, usage_json
        FROM session_records
        ORDER BY updated_at DESC;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            let decoder = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idCStr = sqlite3_column_text(stmt, 0),
                      let kindCStr = sqlite3_column_text(stmt, 1),
                      let titleCStr = sqlite3_column_text(stmt, 2),
                      let projectPathCStr = sqlite3_column_text(stmt, 3),
                      let projectNameCStr = sqlite3_column_text(stmt, 4),
                      let firstPromptCStr = sqlite3_column_text(stmt, 9),
                      let turnsJSONCStr = sqlite3_column_text(stmt, 10),
                      let transcriptPathCStr = sqlite3_column_text(stmt, 11),
                      let placementCStr = sqlite3_column_text(stmt, 13) else {
                    continue
                }

                let id = String(cString: idCStr)
                let kindRaw = String(cString: kindCStr)
                let kind = AgentKind(rawValue: kindRaw) ?? .claudeCode
                let title = String(cString: titleCStr)
                let projectPath = String(cString: projectPathCStr)
                let projectName = String(cString: projectNameCStr)
                let gitBranch = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let modelName = sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let messageCount = Int(sqlite3_column_int64(stmt, 7))
                let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
                let firstPrompt = String(cString: firstPromptCStr)
                let turnsJSON = String(cString: turnsJSONCStr)
                let transcriptPath = String(cString: transcriptPathCStr)
                let worktreeAvailable = sqlite3_column_int(stmt, 12) != 0
                let placementRaw = String(cString: placementCStr)
                let placement = AgentSessionPlacement(rawValue: placementRaw) ?? .local
                let liveStatus = sqlite3_column_text(stmt, 14).map { String(cString: $0) }
                let resumeOverride = sqlite3_column_text(stmt, 15).map { String(cString: $0) }
                let surfaceTag = sqlite3_column_text(stmt, 16).map { String(cString: $0) }
                let mtime = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
                let fileSize = Int(sqlite3_column_int64(stmt, 18))
                let usage = sqlite3_column_text(stmt, 19).flatMap { String(cString: $0).data(using: .utf8) }.flatMap { try? decoder.decode(AgentUsage.self, from: $0) }

                let turnsData = turnsJSON.data(using: .utf8) ?? Data()
                let turns = (try? decoder.decode([AgentHistoryTurn].self, from: turnsData)) ?? []

                let record = AgentSessionRecord(
                    id: id,
                    agentKind: kind,
                    title: title,
                    projectPath: projectPath,
                    projectName: projectName,
                    gitBranch: gitBranch,
                    modelName: modelName,
                    messageCount: messageCount,
                    updatedAt: updatedAt,
                    firstPrompt: firstPrompt,
                    latestTurns: turns,
                    transcriptPath: transcriptPath,
                    worktreeAvailable: worktreeAvailable,
                    placement: placement,
                    liveStatus: liveStatus,
                    resumeCommandOverride: resumeOverride,
                    surfaceTag: surfaceTag,
                    usage: usage
                )
                entries.append(CachedSessionEntry(
                    record: record,
                    mtime: mtime,
                    fileSize: fileSize,
                    transcriptPath: transcriptPath
                ))
            }
        }

        return entries
    }

    /// Prunes session_records, session_fts, and session_index_meta rows whose transcript_path
    /// no longer exists on disk or was not seen in the scan, executed in a single transaction.
    public func pruneMissingSessions(validTranscriptPaths: Set<String>) {
        // Read candidates under the lock, but stat the disk outside it so main-thread callers
        // (loadCachedEntries / needsReindex) never wait on per-row file-system I/O.
        var candidates: [(id: String, path: String)] = []
        lock.lock()
        if let db {
            let sql = "SELECT session_id, transcript_path FROM session_records UNION SELECT session_id, transcript_path FROM session_index_meta;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idC = sqlite3_column_text(stmt, 0), let pathC = sqlite3_column_text(stmt, 1) else { continue }
                    candidates.append((String(cString: idC), String(cString: pathC)))
                }
                sqlite3_finalize(stmt)
            }
        }
        lock.unlock()

        let deadIDs = Set(candidates.lazy.filter { c in
            !c.path.isEmpty && !c.path.hasPrefix("cloud://")
                && !validTranscriptPaths.contains(c.path) && !FileManager.default.fileExists(atPath: c.path)
        }.map(\.id))
        guard !deadIDs.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { return }
        inTransaction("prune") {
            try deleteRows(deadIDs, from: Self.sessionTables, context: "prune delete")
        }
        scheduleIncrementalVacuumLocked()
    }

    /// Deletes a session from session_records, session_fts, and session_index_meta.
    public func deleteSession(sessionID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { return }
        inTransaction("deleteSession") {
            try deleteRows([sessionID], from: Self.sessionTables, context: "delete")
        }
        scheduleIncrementalVacuumLocked()
    }

    /// Indexes or updates a session in the FTS5 virtual table and metadata table.
    public func indexSession(
        sessionID: String,
        title: String,
        firstPrompt: String,
        fullTranscript: String,
        gitBranch: String?,
        repoName: String,
        agentName: String,
        filesEdited: String,
        toolsCalled: String,
        transcriptPath: String,
        mtime: Date,
        fileSize: Int,
        surfaceTag: String? = nil,
        topicSegments: [String]? = nil
    ) {
        indexSessionsBatch([
            SessionIndexItem(
                sessionID: sessionID,
                transcriptPath: transcriptPath,
                mtime: mtime,
                fileSize: fileSize,
                title: title,
                firstPrompt: firstPrompt,
                fullTranscript: fullTranscript,
                gitBranch: gitBranch,
                repoName: repoName,
                agentName: agentName,
                surfaceTag: surfaceTag,
                topicSegments: topicSegments,
                filesEdited: filesEdited,
                toolsCalled: toolsCalled
            )
        ])
    }

    #endif

    /// Payload for batch session indexing.
    public struct SessionIndexItem: Sendable {
        public let sessionID: String
        public let transcriptPath: String
        public let mtime: Date
        public let fileSize: Int
        public let title: String
        public let firstPrompt: String
        public let latestTurnsText: String
        public let fullTranscript: String
        public let transcriptSpool: AgentHistoryTranscriptSpool?
        public let gitBranch: String?
        public let repoName: String
        public let agentName: String
        public let surfaceTag: String?
        public let topicSegments: [String]?
        public let filesEdited: String
        public let toolsCalled: String
        var incremental: AgentHistoryIncrementalFTS.Result? = nil
        var incrementalJSONL: Bool = false
        var projectPath: String? = nil
        var transcriptModifiedAt: Date? = nil
        var incrementalFiles: String = ""
        /// What the person typed; nil when the format only gives the first prompt.
        var prompts: [String]? = nil

        public init(
            sessionID: String,
            transcriptPath: String,
            mtime: Date,
            fileSize: Int,
            title: String,
            firstPrompt: String,
            latestTurnsText: String = "",
            fullTranscript: String,
            transcriptSpool: AgentHistoryTranscriptSpool? = nil,
            gitBranch: String? = nil,
            repoName: String = "",
            agentName: String = "",
            surfaceTag: String? = nil,
            topicSegments: [String]? = nil,
            filesEdited: String = "",
            toolsCalled: String = ""
        ) {
            self.sessionID = sessionID
            self.transcriptPath = transcriptPath
            self.mtime = mtime
            self.fileSize = fileSize
            self.title = title
            self.firstPrompt = firstPrompt
            self.latestTurnsText = latestTurnsText
            self.fullTranscript = fullTranscript
            self.transcriptSpool = transcriptSpool
            self.gitBranch = gitBranch
            self.repoName = repoName
            self.agentName = agentName
            self.surfaceTag = surfaceTag
            self.topicSegments = topicSegments
            self.filesEdited = filesEdited
            self.toolsCalled = toolsCalled
        }
    }

    #if canImport(SQLite3)
    /// Indexes a batch of sessions in a single SQLite transaction with prepared statement reuse.
    public func indexSessionsBatch(_ items: [SessionIndexItem]) {
        let now = nowProvider()
        let itemsToIndex = items.filter { needsReindex(sessionID: $0.sessionID, mtime: $0.mtime, fileSize: $0.fileSize) }.map { item in
            var item = item
            let isExpired = isOlderThan(retentionMaxAge, mtime: item.mtime, referenceDate: now)
            let isCapped = !isExpired && isOlderThan(fullTranscriptMaxAge, mtime: item.mtime, referenceDate: now)
            let provider: AgentKind?
            if item.agentName == AgentKind.claudeCode.displayName { provider = .claudeCode }
            else if item.agentName == AgentKind.antigravity.displayName { provider = .antigravity }
            else if item.agentName == AgentKind.codex.displayName { provider = .codex }
            else { provider = nil }
            if !isExpired, !isCapped, let provider, item.incrementalJSONL {
                let previous = incrementalCursor(sessionID: item.sessionID, path: item.transcriptPath)
                item.incremental = AgentHistoryIncrementalFTS.extract(url: URL(fileURLWithPath: item.transcriptPath), previous: previous, provider: provider)
                if let update = item.incremental {
                    item.incrementalFiles = update.files.joined(separator: " ")
                    item.prompts = update.prompts
                }
            } else if isCapped, let provider, item.incrementalJSONL {
                // An older session keeps only its last turns in full, but what the person asked
                // is small and is how they will look for it, so it is kept whole.
                item.prompts = AgentHistoryIncrementalFTS.extract(url: URL(fileURLWithPath: item.transcriptPath), previous: nil, provider: provider)?.prompts
            }
            return item
        }.filter { item in
            let isExpired = isOlderThan(retentionMaxAge, mtime: item.mtime, referenceDate: now)
            let isCapped = !isExpired && isOlderThan(fullTranscriptMaxAge, mtime: item.mtime, referenceDate: now)
            // A failed JSONL snapshot must retain the old index and cursor for retry.
            if !isExpired, !isCapped, item.incrementalJSONL {
                return item.incremental != nil
            }
            return true
        }
        guard !itemsToIndex.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        inTransaction("indexSessionsBatch") {
            // Skip individual items whose transcript/cursor changed mid-index rather than
            // throwing and rolling back the entire batch.
            var validItems: [SessionIndexItem] = []
            validItems.reserveCapacity(itemsToIndex.count)
            for item in itemsToIndex {
                let isExpired = isOlderThan(retentionMaxAge, mtime: item.mtime, referenceDate: now)
                let isCapped = !isExpired && isOlderThan(fullTranscriptMaxAge, mtime: item.mtime, referenceDate: now)
                let current = incrementalCursorLocked(sessionID: item.sessionID, path: item.transcriptPath)
                if !isExpired, !isCapped, let update = item.incremental {
                    guard current?.offset == update.previous?.offset, current?.digest == update.previous?.digest,
                          update.fileSize == item.fileSize, update.matches(path: item.transcriptPath),
                          item.transcriptModifiedAt.map({ $0 == update.modified }) ?? true else {
                        continue
                    }
                }
                if isExpired || isCapped || item.incremental?.append != true {
                    // An expired session gets no new row, so what the person typed must go here too.
                    let tables = ["session_fts", "session_fts_cursor"] + (isExpired ? [Self.userTextTable] : [])
                    try deleteRows([item.sessionID], from: tables, context: "batch reindex delete")
                }
                try deleteRows([item.sessionID], from: ["session_index_meta"], context: "batch metadata delete")
                validItems.append(item)
            }
            guard !validItems.isEmpty else { return }

            let insertFtsSQL = """
            INSERT INTO session_fts(session_id, title, first_prompt, full_transcript, git_branch, repo_name, agent, files_edited, tools_called)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
            var insertFtsStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertFtsSQL, -1, &insertFtsStmt, nil) == SQLITE_OK,
                  let insertFtsStmt else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_finalize(insertFtsStmt) }
            for item in validItems {
                if isOlderThan(retentionMaxAge, mtime: item.mtime, referenceDate: now) {
                    continue
                }
                let isCapped = isOlderThan(fullTranscriptMaxAge, mtime: item.mtime, referenceDate: now)
                let ftsAgent = (item.surfaceTag?.isEmpty == false) ? "\(item.agentName) \(item.surfaceTag!)" : item.agentName
                var insertedTranscript = false
                func insertTranscriptChunk(_ transcript: String) throws {
                    sqlite3_reset(insertFtsStmt)
                    sqlite3_bind_text(insertFtsStmt, 1, item.sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 2, item.title, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 3, item.firstPrompt, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 4, transcript, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 5, item.gitBranch ?? "", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 6, item.repoName, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 7, ftsAgent, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    let files = item.incremental == nil ? item.filesEdited : item.incrementalFiles
                    let tools = item.incremental.map { $0.tools.joined(separator: " ") } ?? item.toolsCalled
                    sqlite3_bind_text(insertFtsStmt, 8, files, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_bind_text(insertFtsStmt, 9, tools, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    let stepRes = sqlite3_step(insertFtsStmt)
                    guard stepRes == SQLITE_DONE else {
                        logStepFailure(stepRes, context: "insert batch session_fts")
                        throw CocoaError(.fileWriteUnknown)
                    }
                    insertedTranscript = true
                }

                if isCapped {
                    try insertTranscriptChunk(item.latestTurnsText)
                } else if let update = item.incremental {
                    if update.hasText { try update.spool.forEachChunk { try insertTranscriptChunk($0) } }
                    else if !update.files.isEmpty || !update.tools.isEmpty { try insertTranscriptChunk("") }
                } else if let spool = item.transcriptSpool {
                    try spool.forEachChunk { try insertTranscriptChunk($0) }
                } else {
                    try Self.forEachFTSChunk(item.fullTranscript, insertTranscriptChunk)
                }
                if !isCapped, item.incremental?.append != true, let topicSegments = item.topicSegments, !topicSegments.isEmpty {
                    try insertTranscriptChunk("Milestones: " + topicSegments.joined(separator: " · "))
                }
                try writeUserTextLocked(sessionID: item.sessionID, title: item.title, prompts: item.prompts ?? [item.firstPrompt],
                                        promptCount: item.prompts?.count,
                                        append: !isCapped && item.incremental?.append == true)
                if !insertedTranscript && (isCapped || item.incremental?.append != true) { try insertTranscriptChunk("") }
            }

            let cursorSQL = "INSERT OR REPLACE INTO session_fts_cursor(session_id, transcript_path, byte_offset, digest) VALUES (?, ?, ?, ?)"
            var cursorStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, cursorSQL, -1, &cursorStmt, nil) == SQLITE_OK, let cursorStmt else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_finalize(cursorStmt) }
            for item in validItems {
                let isExpired = isOlderThan(retentionMaxAge, mtime: item.mtime, referenceDate: now)
                let isCapped = !isExpired && isOlderThan(fullTranscriptMaxAge, mtime: item.mtime, referenceDate: now)
                guard !isExpired, !isCapped, let update = item.incremental else { continue }
                sqlite3_reset(cursorStmt)
                sqlite3_bind_text(cursorStmt, 1, item.sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(cursorStmt, 2, item.transcriptPath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int64(cursorStmt, 3, Int64(update.cursor.offset))
                sqlite3_bind_text(cursorStmt, 4, update.cursor.digest, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                guard sqlite3_step(cursorStmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }

            let insertMetaSQL = "INSERT INTO session_index_meta(session_id, transcript_path, mtime, file_size) VALUES (?, ?, ?, ?)"
            var insertMetaStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, insertMetaSQL, -1, &insertMetaStmt, nil) == SQLITE_OK,
                  let insertMetaStmt else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_finalize(insertMetaStmt) }
            for item in validItems {
                sqlite3_reset(insertMetaStmt)
                sqlite3_bind_text(insertMetaStmt, 1, item.sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_text(insertMetaStmt, 2, item.transcriptPath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_double(insertMetaStmt, 3, item.mtime.timeIntervalSince1970)
                sqlite3_bind_int64(insertMetaStmt, 4, Int64(item.fileSize))
                let stepRes = sqlite3_step(insertMetaStmt)
                guard stepRes == SQLITE_DONE else {
                    logStepFailure(stepRes, context: "insert batch session_index_meta")
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
        pruneExpiredFTSRowsLocked(maxAge: retentionMaxAge, now: now)
        enforceIndexBudgetLocked()
        scheduleIncrementalVacuumLocked()
    }

    private static func forEachFTSChunk(_ text: String, _ body: (String) throws -> Void) throws {
        let chunkLimit = 256 * 1024
        let overlap = 16 * 1024
        var chunk = ""
        var carry = ""
        for scalar in text.unicodeScalars {
            if chunk.utf8.count + scalar.utf8.count > chunkLimit {
                let combined = carry + chunk
                try body(combined)
                carry = String(combined.unicodeScalars.suffix(overlap))
                chunk = ""
            }
            chunk.unicodeScalars.append(scalar)
        }
        if !chunk.isEmpty || !carry.isEmpty { try body(carry + chunk) }
    }

    /// Searches the FTS5 index for sessions matching query tokens, ranked using bm25() with column weights.
    /// Returns array of matches ordered by bm25 rank (best first).
    public func searchRanked(query: String, limit: Int = 200, includeSnippet: Bool = false, requireAllTokens: Bool = false, includeMetadata: Bool = true, matchingIDs: [String]? = nil) -> [AgentHistoryFTSMatch] {
        if let matchingIDs, matchingIDs.isEmpty { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }

        let rawTokens = clean.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return [] }

        let tokenQueries = rawTokens.map { token in
            let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\"*"
        }
        let ftsQuery = tokenQueries.joined(separator: " OR ")

        // Column weights matching Swift field weights:
        // 0: session_id UNINDEXED = 0.0
        // 1: title = 3.0
        // 2: first_prompt = 1.0
        // 3: full_transcript = 1.0
        // 4: git_branch = 2.5
        // 5: repo_name = 1.5
        // 6: agent = 1.5
        // 7: files_edited = 2.5
        // 8: tools_called = 2.5
        let snippetColumn = includeSnippet ? "snippet(session_fts, 3, char(1), char(2), '...', 24)" : "''"
        let fileColumn = includeMetadata ? "files_edited" : "''"
        let toolColumn = includeMetadata ? "tools_called" : "''"
        let scope = matchingIDs.map { ids in
            " AND session_id IN (" + ids.indices.map { "?\($0 + 3)" }.joined(separator: ",") + ")"
        } ?? ""
        // Each transcript may occupy several FTS rows. Match all terms at session scope,
        // because requiring them in one row loses results across a chunk boundary.
        let tokenStart = 3 + (matchingIDs?.count ?? 0)
        let allTerms = requireAllTokens ? tokenQueries.indices.map { offset in
            " AND session_id IN (SELECT session_id FROM session_fts WHERE session_fts MATCH ?\(tokenStart + offset))"
        }.joined() : ""
        let sql = """
        WITH matched AS (
            SELECT session_id, \(snippetColumn) AS snippet,
                   bm25(session_fts, 0.0, 3.0, 1.0, 1.0, 2.5, 1.5, 1.5, 2.5, 2.5) AS weighted_rank,
                   \(fileColumn) AS files_edited, \(toolColumn) AS tools_called
            FROM session_fts
            WHERE session_fts MATCH ?1\(scope)\(allTerms)
        ), deduplicated AS (
            SELECT session_id, snippet, weighted_rank, files_edited, tools_called,
                   ROW_NUMBER() OVER (PARTITION BY session_id ORDER BY weighted_rank ASC) AS session_row
            FROM matched
        )
        SELECT session_id, snippet, weighted_rank, files_edited, tools_called
        FROM deduplicated
        WHERE session_row = 1
        ORDER BY weighted_rank ASC
        LIMIT ?2;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, ftsQuery, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int(stmt, 2, Int32(limit))
        for (offset, id) in (matchingIDs ?? []).enumerated() {
            sqlite3_bind_text(stmt, Int32(offset + 3), id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        if requireAllTokens {
            for (offset, token) in tokenQueries.enumerated() {
                sqlite3_bind_text(stmt, Int32(tokenStart + offset), token, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }

        var results: [AgentHistoryFTSMatch] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idCStr = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idCStr)
            let rawSnippet = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            // FTS can return the beginning of a column even when the query matched only
            // metadata. Never present that unrelated text as evidence for a match.
            let snippet = rawSnippet.contains("\u{1}")
                ? rawSnippet.replacingOccurrences(of: "\u{1}", with: "").replacingOccurrences(of: "\u{2}", with: "")
                : ""
            let rank = sqlite3_column_double(stmt, 2)
            let filesEdited = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let toolsCalled = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""

            results.append(AgentHistoryFTSMatch(
                sessionID: id,
                snippet: snippet,
                rank: rank,
                filesEdited: filesEdited,
                toolsCalled: toolsCalled
            ))
        }
        return results
    }

    /// FTS's unicode61 tokenizer does not segment Thai words. Search the indexed text
    /// as a substring so a term inside a Thai sentence can still find old transcripts.
    public func searchSubstring(query: String, includeEvidence: Bool = true, matchingIDs: [String]? = nil) -> [AgentHistoryFTSMatch] {
        if let matchingIDs, matchingIDs.isEmpty { return [] }
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        let snippetColumn = includeEvidence ? """
          CASE WHEN instr(lower(full_transcript), lower(?1)) > 0
            THEN substr(full_transcript, max(1, instr(lower(full_transcript), lower(?1)) - 80), 200)
            ELSE '' END
        """ : "''"
        let fileColumn = includeEvidence ? "files_edited" : "''"
        let toolColumn = includeEvidence ? "tools_called" : "''"
        let scope = matchingIDs.map { ids in
            " AND session_id IN (" + ids.indices.map { "?\($0 + 2)" }.joined(separator: ",") + ")"
        } ?? ""
        let sql = """
        SELECT session_id, \(snippetColumn), \(fileColumn), \(toolColumn)
        FROM session_fts
        WHERE (instr(lower(title), lower(?1)) > 0
           OR instr(lower(first_prompt), lower(?1)) > 0
           OR instr(lower(full_transcript), lower(?1)) > 0
           OR instr(lower(git_branch), lower(?1)) > 0
           OR instr(lower(repo_name), lower(?1)) > 0
           OR instr(lower(agent), lower(?1)) > 0
           OR instr(lower(files_edited), lower(?1)) > 0
           OR instr(lower(tools_called), lower(?1)) > 0)\(scope);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, clean, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        for (offset, id) in (matchingIDs ?? []).enumerated() {
            sqlite3_bind_text(stmt, Int32(offset + 2), id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var matches: [AgentHistoryFTSMatch] = []
        var seenSessionIDs = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            guard seenSessionIDs.insert(id).inserted else { continue }
            matches.append(AgentHistoryFTSMatch(
                sessionID: id,
                snippet: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                filesEdited: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                toolsCalled: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            ))
        }
        return matches
    }

    /// Searches the FTS5 index for sessions matching query tokens.
    /// Returns dictionary mapping session_id to its match metadata.
    public func search(query: String, limit: Int = 200) -> [String: AgentHistoryFTSMatch] {
        let ranked = searchRanked(query: query, limit: limit, includeSnippet: true)
        var dict: [String: AgentHistoryFTSMatch] = [:]
        dict.reserveCapacity(ranked.count)
        for match in ranked {
            dict[match.sessionID] = match
        }
        return dict
    }
    #else
    func incrementalCursor(sessionID: String, path: String) -> AgentHistoryIncrementalFTS.Cursor? { nil }
    public func needsReindex(sessionID: String, mtime: Date, fileSize: Int) -> Bool { false }
    public func indexSession(
        sessionID: String,
        title: String,
        firstPrompt: String,
        fullTranscript: String,
        gitBranch: String?,
        repoName: String,
        agentName: String,
        filesEdited: String,
        toolsCalled: String,
        transcriptPath: String,
        mtime: Date,
        fileSize: Int,
        surfaceTag: String? = nil,
        topicSegments: [String]? = nil
    ) {}
    public func indexSessionsBatch(_ items: [SessionIndexItem]) {}
    public func saveRecordsBatch(_ entries: [(record: AgentSessionRecord, mtime: Date, fileSize: Int)]) {}
    public func saveRecordsBatch(_ entries: [CachedSessionEntry]) {}
    public func saveRecord(_ record: AgentSessionRecord, mtime: Date, fileSize: Int) {}
    public func loadCachedEntries() -> [CachedSessionEntry] { [] }
    public func pruneMissingSessions(validTranscriptPaths: Set<String>) {}
    public func deleteSession(sessionID: String) {}
    public func incrementalVacuum(pages: Int = 0) {}
    @discardableResult
    public func pruneExpiredFTSRows(olderThanDays: Int? = nil, now: Date? = nil) -> Int { 0 }
    public func searchRanked(query: String, limit: Int = 200, includeSnippet: Bool = false, requireAllTokens: Bool = false, includeMetadata: Bool = true, matchingIDs: [String]? = nil) -> [AgentHistoryFTSMatch] { [] }
    public func searchSubstring(query: String, includeEvidence: Bool = true, matchingIDs: [String]? = nil) -> [AgentHistoryFTSMatch] { [] }
    public func search(query: String, limit: Int = 200) -> [String: AgentHistoryFTSMatch] { [:] }
    #endif
}
