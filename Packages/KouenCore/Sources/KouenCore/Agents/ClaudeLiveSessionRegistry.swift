import Foundation

/// Claude sessions running on this Mac right now, from `~/.claude/sessions/<pid>.json`. Claude
/// Desktop, mobile (`claude rc`) and terminal sessions all write one. The format is undocumented,
/// so anything unexpected makes the answer "unknown" rather than "not running".
public struct ClaudeLiveSessionRegistry: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let pid: Int32
        public let sessionID: String
        public let startedAt: Date?
        /// `cli` for a terminal session. A mobile session under `claude rc` has its own process with
        /// another value, even when the server itself runs in a Kouen pane.
        public let entrypoint: String?
        public var cwd: String?
        /// `busy` while Claude works, `idle` when it stops. Other values are not proven.
        public var status: String?
        /// A name the user gave. Claude's own derived names repeat the folder's.
        public var userName: String?
        public var updatedAt: Date?

        func isTerminal(in kouenPIDs: Set<Int32>) -> Bool { entrypoint == "cli" && kouenPIDs.contains(pid) }
    }

    /// The Claude process in a Kouen pane that has this session open.
    public func kouenPID(sessionID: String, in kouenPIDs: Set<Int32>) -> Int32? {
        entries.first { $0.sessionID == sessionID && $0.isTerminal(in: kouenPIDs) }?.pid
    }

    public let entries: [Entry]
    /// False when the folder or a running process's file could not be read.
    public let isReliable: Bool

    public static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/sessions")

    public init(entries: [Entry], isReliable: Bool) {
        self.entries = entries
        self.isReliable = isReliable
    }

    public static func read(
        directory: URL = defaultDirectory,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }
    ) -> ClaudeLiveSessionRegistry {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return ClaudeLiveSessionRegistry(entries: [], isReliable: false)
        }
        var entries: [Entry] = []
        var isReliable = true
        // Only `<pid>.json`: other files in the folder are Claude's own (keys among them).
        for name in names where name.hasSuffix(".json") {
            guard let pid = Int32(name.dropLast(".json".count)), pid > 0, isAlive(pid) else { continue }
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sessionID = json["sessionId"] as? String, !sessionID.isEmpty else {
                isReliable = false
                continue
            }
            func date(_ key: String) -> Date? { (json[key] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }
            entries.append(Entry(
                pid: pid, sessionID: sessionID, startedAt: date("startedAt"), entrypoint: json["entrypoint"] as? String,
                cwd: json["cwd"] as? String, status: json["status"] as? String,
                userName: json["nameSource"] as? String == "user" ? json["name"] as? String : nil,
                updatedAt: date("statusUpdatedAt") ?? date("updatedAt")))
        }
        return ClaudeLiveSessionRegistry(entries: entries, isReliable: isReliable)
    }
}
