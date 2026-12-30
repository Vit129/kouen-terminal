import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(SQLite3)
import SQLite3
#endif

/// Small shared process/pid helpers for per-provider session locators.
enum AgentProcessProbe {
    static let uuidPattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"

    static func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        defer { try? out.fileHandleForReading.close() }
        do { try p.run() } catch { try? out.fileHandleForWriting.close(); return nil }
        try? out.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func args(pid: Int32) -> String? { run("/bin/ps", ["-p", String(pid), "-o", "args="]) }

    static func openFiles(pid: Int32) -> String? { run("/usr/sbin/lsof", ["-n", "-P", "-F", "n", "-p", String(pid)]) }

    static func firstMatch(_ pattern: String, in text: String, group: Int = 1) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: group), in: text) else { return nil }
        return String(text[r])
    }

    static func startTime(pid: Int32) -> Date? {
        #if canImport(Darwin)
        return info(pid: pid).map {
            Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1_000_000)
        }
        #else
        return nil
        #endif
    }

    static func parentPID(of pid: Int32) -> Int32? {
        #if canImport(Darwin)
        return info(pid: pid).map { Int32(bitPattern: $0.pbi_ppid) }
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    private static func info(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { return nil }
        return info
    }
    #endif
}

extension CodexSessionLocator {
    static func sessionIDFromArgs(_ args: String) -> String? {
        AgentProcessProbe.firstMatch(#"\bresume\s+("# + AgentProcessProbe.uuidPattern + ")", in: args)
    }

    static func sessionIDFromOpenFiles(_ lsofOutput: String) -> String? {
        for line in lsofOutput.split(separator: "\n") where line.hasPrefix("n") {
            let path = String(line.dropFirst())
            if let id = AgentProcessProbe.firstMatch(#"/rollout-[^/]*?("# + AgentProcessProbe.uuidPattern + #")\.jsonl$"#, in: path) {
                return id
            }
        }
        return nil
    }

    /// Resolves the Codex session ID owned by `pid` (exact PID ownership first, mtime-gated transcript fallback).
    public static func sessionID(
        pid: Int32,
        surfaceCwd: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard pid > 0 else { return nil }
        if let a = AgentProcessProbe.args(pid: pid), let id = sessionIDFromArgs(a) { return id }
        if let f = AgentProcessProbe.openFiles(pid: pid), let id = sessionIDFromOpenFiles(f) { return id }
        guard let start = AgentProcessProbe.startTime(pid: pid),
              let url = transcriptURL(pid: pid, surfaceCwd: surfaceCwd, home: home),
              let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              mtime >= start.addingTimeInterval(-5) else { return nil }
        return AgentProcessProbe.firstMatch("(" + AgentProcessProbe.uuidPattern + #")\.jsonl$"#, in: url.lastPathComponent)
    }
}

public enum CopilotSessionLocator {
    static func sessionIDFromArgs(_ args: String) -> String? {
        AgentProcessProbe.firstMatch(#"--resume(?:=|\s+)([A-Za-z0-9][A-Za-z0-9._-]{7,})"#, in: args)
    }

    public static func sessionID(
        pid: Int32,
        surfaceCwd: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard pid > 0 else { return nil }
        if let a = AgentProcessProbe.args(pid: pid), let id = sessionIDFromArgs(a) { return id }
        #if canImport(SQLite3)
        guard let cwd = surfaceCwd, !cwd.isEmpty, let start = AgentProcessProbe.startTime(pid: pid) else { return nil }
        let dbURL = home.appendingPathComponent(".copilot/session-store.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, updated_at FROM sessions WHERE cwd = ? ORDER BY updated_at DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cwd, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let idC = sqlite3_column_text(stmt, 0) else { return nil }
        let id = String(cString: idC)
        guard let tsC = sqlite3_column_text(stmt, 1) else { return nil }
        let ts = String(cString: tsC)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let g = ISO8601DateFormatter()
        guard let date = f.date(from: ts) ?? g.date(from: ts), date >= start.addingTimeInterval(-5) else { return nil }
        return id
        #else
        return nil
        #endif
    }
}
