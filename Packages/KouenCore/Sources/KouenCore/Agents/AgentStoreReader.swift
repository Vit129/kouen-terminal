#if canImport(SQLite3)
import Foundation
import SQLite3

/// Opens another agent's SQLite store without ever writing to it.
enum AgentStoreReader {
    /// A store in WAL mode cannot be opened read-only once its agent has quit and removed the
    /// `-wal` and `-shm` files: SQLite answers "unable to open database file", and that agent's
    /// history looks empty. With no `-wal` everything is in the main file, so it is read as is.
    static func open(_ path: String) -> OpaquePointer? {
        if let db = open(path, flags: SQLITE_OPEN_READONLY) { return db }
        let files = FileManager.default
        guard files.fileExists(atPath: path), !files.fileExists(atPath: path + "-wal") else { return nil }
        return open(URL(fileURLWithPath: path).absoluteString + "?immutable=1", flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
    }

    private static func open(_ name: String, flags: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(name, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        // The failure shows on the first read, not on open. A busy store is not a failed one.
        let status = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master;", nil, nil, nil)
        guard status != SQLITE_CANTOPEN else {
            sqlite3_close(db)
            return nil
        }
        return db
    }
}
#endif
