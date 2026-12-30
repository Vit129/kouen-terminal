import Foundation

/// Remembers what a transcript cannot say: which sessions Kouen started, which original a copy
/// came from, and which external sessions were already opened here.
public actor ClaudeSessionOriginStore {
    public static let shared = ClaudeSessionOriginStore()

    private struct Saved: Codable, Equatable {
        struct Item: Codable, Equatable {
            var origin: ClaudeSessionOrigin?
            var opened: Bool
            var savedAt: Date
            /// The newest copy opened in Kouen, and when.
            var copyID: String?
            var copiedAt: Date?
            /// agy continues in the same conversation: whether a pane shows it, and when that ended.
            var isInPane: Bool?
            var closedAt: Date?
        }
        var sessions: [String: Item] = [:]
    }

    static let maxItems = 5000

    private let fileURL: URL
    private let projectsDirectory: URL
    private var saved: Saved
    /// Transcript heads never change once they hold an entrypoint.
    private var heads: [String: ClaudeTranscriptHead] = [:]

    public init(
        fileURL: URL = KouenPaths.applicationSupport.appendingPathComponent("claude-session-origins.json"),
        projectsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    ) {
        self.fileURL = fileURL
        self.projectsDirectory = projectsDirectory
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        saved = (try? Data(contentsOf: fileURL)).flatMap { try? decoder.decode(Saved.self, from: $0) } ?? Saved()
    }

    // MARK: - Origin

    func origin(id: String, transcript: URL) -> ClaudeSessionOrigin? {
        saved.sessions[id]?.origin ?? .external(entrypoint: head(id: id, transcript: transcript)?.entrypoint)
    }

    /// Adds the origin tag to local Claude rows.
    func tagged(_ records: [AgentSessionRecord]) -> [AgentSessionRecord] {
        records.map { record in
            guard record.agentKind == .claudeCode, record.surfaceTag == nil, record.transcriptPath.hasPrefix("/"),
                  let origin = origin(id: record.id, transcript: URL(fileURLWithPath: record.transcriptPath)) else { return record }
            return record.withSurfaceTag(origin.rawValue)
        }
    }

    /// Records sessions that a process in a Kouen pane started. A session older than its process was
    /// resumed there, not started, and mobile/Desktop ones keep the origin their transcript proves.
    func recordKouenStarts(_ registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>) {
        for entry in registry.entries where entry.isTerminal(in: kouenPIDs) && saved.sessions[entry.sessionID]?.origin == nil {
            guard let processStart = entry.startedAt, let transcript = transcriptURL(id: entry.sessionID),
                  let head = head(id: entry.sessionID, transcript: transcript), let entrypoint = head.entrypoint,
                  ClaudeSessionOrigin.external(entrypoint: entrypoint) == nil,
                  let started = head.startedAt, started >= processStart.addingTimeInterval(-5) else { continue }
            update(entry.sessionID) { $0.origin = .kouen }
        }
        save()
    }

    // MARK: - Opened

    func openedIDs() -> Set<String> { Set(saved.sessions.filter(\.value.opened).keys) }

    /// For a copy, also stores its origin: its own transcript will say `cli`.
    public func markOpened(id: String, origin: ClaudeSessionOrigin?, copyID: String?, now: Date = Date()) {
        update(id) {
            $0.opened = true
            if let copyID {
                $0.copyID = copyID
                $0.copiedAt = now
            }
        }
        if let copyID {
            update(copyID) {
                $0.origin = origin
                $0.opened = true
            }
        }
        save()
    }

    /// Leaves out a phone job whose copy in Kouen took over. It stays while the copy did not start, while it
    /// still works, and comes back when the phone adds something the copy does not have.
    public func withoutCopied(_ jobs: [PhoneJob], registry: ClaudeLiveSessionRegistry) -> [PhoneJob] {
        jobs.filter { job in
            guard !job.isWorking, let item = saved.sessions[job.id], let copyID = item.copyID, let copiedAt = item.copiedAt,
                  job.updatedAt ?? .distantPast <= copiedAt else { return true }
            return !registry.entries.contains { $0.sessionID == copyID } && transcriptURL(id: copyID) == nil
        }
    }

    /// Leaves out an agy job that was continued in a Kouen pane and closed there, until something new happens
    /// in it. `openIDs` are the conversations in panes now. A job that was working when its pane closed stopped with it.
    public func withoutClosed(_ jobs: [PhoneJob], openIDs: Set<String>, now: Date = Date()) -> [PhoneJob] {
        let openIDs = Set(openIDs.map { $0.lowercased() })
        for id in openIDs where saved.sessions[id]?.isInPane != true { update(id) { $0.isInPane = true } }
        for (id, item) in saved.sessions where item.isInPane == true && !openIDs.contains(id) {
            update(id) {
                $0.isInPane = false
                // The file keeps whole seconds, rounded down, and agy writes once more when it ends.
                $0.closedAt = now.addingTimeInterval(1)
            }
        }
        save()
        return jobs.filter { job in
            guard let closedAt = saved.sessions[job.id.lowercased()]?.closedAt else { return true }
            return job.updatedAt ?? .distantPast > closedAt
        }
    }

    // MARK: - Plan

    /// What to do with a session right now. Reads its transcript again: a list row may be old.
    public func openPlan(
        id: String, projectPath: String, registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>, now: Date = Date()
    ) -> (plan: ExternalSessionOpenPlan, origin: ClaudeSessionOrigin?) {
        let transcript = transcriptURL(id: id)
        let origin = transcript.flatMap { self.origin(id: id, transcript: $0) }
        let updated = transcript.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        let live = ExternalSessionOpenPlan.liveState(
            id: id, updatedAt: updated ?? .distantPast, isExternal: origin?.isExternal == true,
            registry: registry, kouenPIDs: kouenPIDs, now: now)
        return (.make(live: live, folderExists: ExternalSessionOpenPlan.folderExists(projectPath)), origin)
    }

    // MARK: - Rows

    /// One refresh of the "From mobile & Desktop" section.
    public func externalRows(
        registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>, now: Date = Date()
    ) -> [ExternalSessionRow] {
        recordKouenStarts(registry, kouenPIDs: kouenPIDs)
        return ExternalSessionList.rows(
            sessions: recentExternalSessions(now: now), opened: openedIDs(), registry: registry,
            kouenPIDs: kouenPIDs, now: now, folderExists: ExternalSessionOpenPlan.folderExists)
    }

    func recentExternalSessions(now: Date) -> [ExternalClaudeSession] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let folders = (try? FileManager.default.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        }.compactMap { file in
            // The id ends up in a shell command, so it must be a real UUID.
            let id = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "jsonl", UUID(uuidString: id) != nil,
                  let updated = try? file.resourceValues(forKeys: Set(keys)).contentModificationDate,
                  now.timeIntervalSince(updated) <= ExternalSessionList.window,
                  let origin = origin(id: id, transcript: file), origin.isExternal,
                  let head = head(id: id, transcript: file), let cwd = head.cwd else { return nil }
            return ExternalClaudeSession(
                id: id, origin: origin, title: head.title ?? "Claude Session \(id.prefix(8))", projectPath: cwd, updatedAt: updated)
        }
    }

    // MARK: - Files

    private func head(id: String, transcript: URL) -> ClaudeTranscriptHead? {
        if let known = heads[id] { return known }
        guard let head = ClaudeTranscriptHead.read(transcript) else { return nil }
        if head.entrypoint != nil, head.title != nil { heads[id] = head }
        return head
    }

    private func transcriptURL(id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        let folders = (try? FileManager.default.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        return folders.lazy.map { $0.appendingPathComponent("\(id).jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private var needsSave = false

    private func update(_ id: String, _ change: (inout Saved.Item) -> Void) {
        var item = saved.sessions[id] ?? Saved.Item(origin: nil, opened: false, savedAt: Date())
        change(&item)
        saved.sessions[id] = item
        needsSave = true
    }

    private func save() {
        guard needsSave else { return }
        needsSave = false
        if saved.sessions.count > Self.maxItems {
            let kept = saved.sessions.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(Self.maxItems)
            saved.sessions = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(saved) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        KouenPaths.atomicWrite(data, to: fileURL, label: "ClaudeSessionOriginStore")
    }
}
