#if canImport(SQLite3)
import Foundation
import KouenIPC
import os
import SQLite3

/// Conversations started from the phone through `agy remote-control`, which runs them in a background service.
public enum AntigravityPhoneJobs {
    /// `trajectory_meta.source` of a conversation the phone started; one started in a terminal has 17. Found by
    /// comparing 1,406 conversations on 2026-12-30: agy does not document it. One started in a terminal and
    /// continued on the phone keeps 17, so it is not listed.
    static let phoneSource: Int32 = 18
    /// The service keeps every conversation, so only recent ones are listed.
    static let recent: TimeInterval = 7 * 24 * 60 * 60

    /// Newest first. `openIDs` are conversations a Kouen pane shows already. Does file I/O: never call it on the main thread.
    public static func read(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, openIDs: Set<String> = [], now: Date = Date()
    ) -> [PhoneJob] {
        let base = home.appendingPathComponent(".gemini/antigravity-cli")
        guard let db = AgentStoreReader.open(base.appendingPathComponent("conversation_summaries.db").path) else { return [] }
        defer { sqlite3_close(db) }
        let sql = """
            SELECT conversation_id, title, preview, workspace_uris, not_fully_idle, last_modified_time FROM conversation_summaries
            WHERE non_top_level = 0 AND killed = 0 AND last_modified_time > ? ORDER BY last_modified_time DESC;
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        // Text in UTC, "2026-12-29 23:41:15.758226+00:00"; match `+00:00` because `Z` sorts after `.` and `+`.
        let since = now.addingTimeInterval(-recent).formatted(.iso8601.dateTimeSeparator(.space))
            .replacingOccurrences(of: "Z", with: "+00:00")
        sqlite3_bind_text(statement, 1, since, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))

        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        let openIDs = Set(openIDs.map { $0.lowercased() })
        var jobs: [PhoneJob] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = text(0)
            // The ID ends up in a file path and a shell command, so it must be a real UUID.
            guard UUID(uuidString: id) != nil, !openIDs.contains(id.lowercased()), let folder = folder(text(3)),
                  source(of: id, in: base) == phoneSource else { continue }
            let title = [text(1), text(2)].first { !$0.isEmpty } ?? (folder as NSString).lastPathComponent
            jobs.append(PhoneJob(
                id: id, agent: .antigravity, hostPID: nil, title: title, projectPath: folder,
                isWorking: sqlite3_column_int(statement, 4) != 0, updatedAt: date(text(5))))
        }
        return jobs
    }

    /// Conversations opened in Kouen panes with `agy --conversation <id>`, which is also what continuing a job does.
    public static func openIDs(panePIDs: Set<Int32>) -> Set<String> {
        Set(panePIDs.compactMap(AntigravitySessionLocator.conversationIDOnCommandLine))
    }

    /// A conversation keeps its source, so its store is opened once. Opening one touches its -shm file, and
    /// Kouen reads again when a file in this folder changes: opening them each time would never stop.
    private static let sources = OSAllocatedUnfairLock<[String: Int32]>(initialState: [:])

    private static func source(of id: String, in base: URL) -> Int32? {
        let path = base.appendingPathComponent("conversations/\(id).db").path
        if let known = sources.withLock({ $0[path] }) { return known }
        guard let source = readSource(path) else { return nil }
        sources.withLock { $0[path] = source }
        return source
    }

    private static func readSource(_ path: String) -> Int32? {
        guard let db = AgentStoreReader.open(path) else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT source FROM trajectory_meta LIMIT 1;", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : nil
    }

    /// The first of `["file:///…"]`.
    static func folder(_ uris: String) -> String? {
        let list = try? JSONDecoder().decode([String].self, from: Data(uris.utf8))
        return list?.first.flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0.path : nil }
    }

    static func date(_ text: String) -> Date? {
        let seconds = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: seconds.replacingOccurrences(of: " ", with: "T"))
    }
}
#endif
