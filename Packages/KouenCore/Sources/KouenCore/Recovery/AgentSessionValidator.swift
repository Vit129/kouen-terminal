import Foundation
import KouenIPC
#if canImport(SQLite3)
import SQLite3
#endif

/// Whether a saved agent session can still be found in the provider's local store.
public enum AgentSessionExistence: Sendable, Equatable {
    case exists
    /// Confirmed absent from the local store (deleted/pruned).
    case missing(reason: String)
    /// Cannot be proven locally; policy treats this as resumable and relies on runtime verification.
    case unknown
}

/// Fast, subprocess-free pre-flight check run before injecting a resume command.
public enum AgentSessionValidator: Sendable {
    public static func existence(
        kind: AgentKind,
        sessionID: String,
        cwd: String? = nil,
        mode: AgentSessionMode = .local,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentSessionExistence {
        let sid = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, !sid.contains("/"), !sid.contains("..") else { return .unknown }
        let short = String(sid.prefix(8))
        switch kind {
        case .claudeCode:
            if mode == .cloud { return .unknown }
            let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
            guard FileManager.default.fileExists(atPath: projects.path) else { return .unknown }
            if let cwd, !cwd.isEmpty {
                let dir = String(cwd.map { $0.isLetter || $0.isNumber ? $0 : "-" })
                let direct = projects.appendingPathComponent(dir).appendingPathComponent("\(sid).jsonl")
                if FileManager.default.fileExists(atPath: direct.path) { return .exists }
            }
            if AutomationSessionPlan.claudeTranscriptExists(sessionID: sid, projectsDir: projects) { return .exists }
            return .missing(reason: "Claude transcript \(short)… not found in ~/.claude/projects")
        case .antigravity:
            let bases = [".gemini/antigravity-cli", ".gemini/antigravity"].map { home.appendingPathComponent($0, isDirectory: true) }
            let present = bases.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !present.isEmpty else { return .unknown }
            var hadUnreadableDB = false
            for base in present {
                if FileManager.default.fileExists(atPath: base.appendingPathComponent("brain/\(sid)").path) { return .exists }
                let db = base.appendingPathComponent("conversation_summaries.db")
                if let found = rowExists(db: db, sql: "SELECT 1 FROM conversation_summaries WHERE conversation_id = ? LIMIT 1", arg: sid) {
                    if found { return .exists }
                } else if FileManager.default.fileExists(atPath: db.path) {
                    hadUnreadableDB = true
                }
            }
            if hadUnreadableDB { return .unknown }
            return .missing(reason: "Antigravity conversation \(short)… not found on disk")
        case .codex:
            let root = home.appendingPathComponent(".codex", isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.path) else { return .unknown }
            for sub in ["sessions", "archived_sessions"] {
                if rolloutExists(sid: sid, under: root.appendingPathComponent(sub, isDirectory: true)) { return .exists }
            }
            if let index = try? String(contentsOf: root.appendingPathComponent("session_index.jsonl"), encoding: .utf8),
               index.contains(sid) { return .exists }
            return .missing(reason: "Codex rollout \(short)… not found in ~/.codex")
        case .copilot:
            let db = home.appendingPathComponent(".copilot/session-store.db")
            guard FileManager.default.fileExists(atPath: db.path) else { return .unknown }
            guard let found = rowExists(db: db, sql: "SELECT 1 FROM sessions WHERE id = ? LIMIT 1", arg: sid) else { return .unknown }
            return found ? .exists : .missing(reason: "Copilot session \(short)… not found in session-store.db")
        default:
            return .unknown
        }
    }

    /// nil = DB unreadable / schema mismatch (cannot prove anything).
    private static func rowExists(db url: URL, sql: String, arg: String) -> Bool? {
        #if canImport(SQLite3)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, arg, -1, transient)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
        #else
        return nil
        #endif
    }

    private static func rolloutExists(sid: String, under dir: URL) -> Bool {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return false }
        var visited = 0
        for case let url as URL in en {
            visited += 1
            if visited > 20_000 { return true } // too large to prove absence; do not claim missing
            if url.lastPathComponent.contains(sid) { return true }
        }
        return false
    }
}
