import Foundation
import KouenIPC
#if canImport(SQLite3)
import SQLite3
#endif

/// A turn snippet in an agent session history.
public struct AgentHistoryTurn: Sendable, Equatable, Codable {
    public let role: String // "YOU" or "AGENT"
    public let content: String
    /// Working directory recorded by the provider for this part of the conversation.
    public let projectPath: String?

    public init(role: String, content: String, projectPath: String? = nil) {
        self.role = role
        self.content = content
        self.projectPath = projectPath
    }
}

/// Where a session is actually running, learned from a live CLI listing (`claude agents
/// --json` today; a per-vendor equivalent could feed the same field later) rather than
/// inferred from an on-disk transcript. `.local` is the default for every other scanner in
/// this file — a plain transcript is silent about where its session is running right now.
public enum AgentSessionPlacement: String, Sendable, Equatable, Codable {
    case local
    /// Running on this machine, and currently steerable from the Claude Desktop/mobile app or
    /// claude.ai/code (`claude --remote-control`).
    case remoteControl = "remote-control"
    /// Running in an Anthropic cloud container (`claude --cloud`) — its transcript lives there,
    /// not on this disk, so `scanClaude()`'s JSONL walk can never see it on its own.
    case cloud
    /// Running locally, detached from any terminal (`claude --bg`).
    case background
    /// Copilot Chat inside VS Code — its own store, which the Copilot CLI can't resume. View
    /// and handoff only.
    case vscode
}

/// A parsed agent session record from local transcripts.
public struct AgentSessionRecord: Identifiable, Sendable, Equatable {
    public let id: String
    public let agentKind: AgentKind
    public let title: String
    public let projectPath: String
    public let projectName: String
    public let gitBranch: String?
    public let modelName: String?
    public let messageCount: Int
    public let updatedAt: Date
    public let firstPrompt: String
    public let latestTurns: [AgentHistoryTurn]
    public let transcriptPath: String
    public let worktreeAvailable: Bool
    /// `.local` unless a live CLI listing (`scanClaudeAgentsCLI`) matched this record by id or
    /// supplied it outright — see `AgentSessionPlacement`.
    public let placement: AgentSessionPlacement
    /// Live status string from that same listing (e.g. `"busy"`/`"idle"`), `nil` for a
    /// transcript-only record with no live counterpart found.
    public let liveStatus: String?
    /// When set, History resume uses this verbatim instead of `agentKind.resumeCommand(...)` —
    /// needed for `.cloud`/`.background` placements, where a plain `--resume` either can't
    /// reach the session or races its live process for the session lock.
    public let resumeCommandOverride: String?
    /// Surface descriptor for multi-surface agents (e.g. `"2.0"`, `"Web"`, `"IDE"`, `"CLI"`,
    /// `"Archived"`, `"ChatGPT"`, `"VS Code"`, `"Insiders"`, `"ADO"`, `"GitHub"`).
    public let surfaceTag: String?
    /// Topic segments / milestones detected in this session (e.g. `["Happy vs Orca", "P51 Mobile Companion", "P52 History"]`).
    public let topicSegments: [String]?
    /// Token counts, context utilization, and cost metrics if captured from the transcript.
    public let usage: AgentUsage?

    public struct MatchLocationInfo: Sendable, Equatable {
        public let turnIndex: Int? // 0-based
        public let totalTurns: Int
        public let relativePosition: String // "early in session", "mid session", "late in session", or "start of session"
        public let description: String // e.g. "late in session · turn 42/50"
        public let matchedTurnContent: String?

        public init(
            turnIndex: Int?,
            totalTurns: Int,
            relativePosition: String,
            description: String,
            matchedTurnContent: String?
        ) {
            self.turnIndex = turnIndex
            self.totalTurns = totalTurns
            self.relativePosition = relativePosition
            self.description = description
            self.matchedTurnContent = matchedTurnContent
        }
    }

    public init(
        id: String,
        agentKind: AgentKind,
        title: String,
        projectPath: String,
        projectName: String,
        gitBranch: String? = nil,
        modelName: String? = nil,
        messageCount: Int,
        updatedAt: Date,
        firstPrompt: String,
        latestTurns: [AgentHistoryTurn] = [],
        transcriptPath: String,
        worktreeAvailable: Bool,
        placement: AgentSessionPlacement = .local,
        liveStatus: String? = nil,
        resumeCommandOverride: String? = nil,
        surfaceTag: String? = nil,
        topicSegments: [String]? = nil,
        usage: AgentUsage? = nil
    ) {
        self.id = id
        self.agentKind = agentKind
        self.title = title
        self.projectPath = projectPath
        self.projectName = projectName
        self.gitBranch = gitBranch
        self.modelName = modelName
        self.messageCount = messageCount
        self.updatedAt = updatedAt
        self.firstPrompt = firstPrompt
        self.latestTurns = latestTurns
        self.transcriptPath = transcriptPath
        self.worktreeAvailable = worktreeAvailable
        self.placement = placement
        self.liveStatus = liveStatus
        self.resumeCommandOverride = resumeCommandOverride
        self.surfaceTag = surfaceTag
        self.topicSegments = topicSegments ?? Self.detectTopicSegments(title: title, firstPrompt: firstPrompt, turns: latestTurns)
        self.usage = usage
    }

    /// Breadcrumbs for mixed-topic sessions (e.g. `"Happy vs Orca → P51 Companion → P52 History"`).
    public var topicBreadcrumbs: String? {
        guard let topicSegments, topicSegments.count > 1 else { return nil }
        return topicSegments.joined(separator: " → ")
    }

    /// Calculates where in the session a query matched (turn index and early/mid/late position).
    public func matchLocation(for query: String) -> MatchLocationInfo? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowerTrimmed = trimmed.lowercased()
        let tokens = lowerTrimmed.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.count >= 2 }
        guard !tokens.isEmpty else { return nil }

        let total = latestTurns.count
        if total > 0 {
            for (i, turn) in latestTurns.enumerated() {
                let lower = turn.content.lowercased()
                if tokens.contains(where: { lower.contains($0) }) {
                    let ratio = Double(i + 1) / Double(total)
                    let pos = ratio <= 0.33 ? "early in session" : (ratio <= 0.67 ? "mid session" : "late in session")
                    return MatchLocationInfo(
                        turnIndex: i,
                        totalTurns: total,
                        relativePosition: pos,
                        description: "\(pos) · turn \(i + 1)/\(total)",
                        matchedTurnContent: turn.content
                    )
                }
            }
        }

        let lowerTitle = title.lowercased()
        if lowerTitle.contains(lowerTrimmed) || (!lowerTrimmed.isEmpty && lowerTrimmed.contains(lowerTitle)) {
            return MatchLocationInfo(
                turnIndex: nil,
                totalTurns: total,
                relativePosition: "title",
                description: "title match",
                matchedTurnContent: nil
            )
        }

        let lowerPrompt = firstPrompt.lowercased()
        if lowerPrompt.contains(lowerTrimmed) || tokens.contains(where: { lowerPrompt.contains($0) }) {
            return MatchLocationInfo(
                turnIndex: 0,
                totalTurns: max(1, total),
                relativePosition: "start of session",
                description: "start of session · prompt",
                matchedTurnContent: firstPrompt
            )
        }

        if tokens.contains(where: { lowerTitle.contains($0) }) {
            return MatchLocationInfo(
                turnIndex: nil,
                totalTurns: total,
                relativePosition: "title",
                description: "title match",
                matchedTurnContent: nil
            )
        }

        return nil
    }

    /// Automatically detects topic milestones in longer sessions based on prompt shifts and planning steps.
    public static func detectTopicSegments(title: String, firstPrompt: String, turns: [AgentHistoryTurn]) -> [String]? {
        guard turns.count >= 6 else { return nil }

        var segments: [String] = []
        let initialTopic = cleanTopicSnippet(title.isEmpty ? firstPrompt : title)
        if !initialTopic.isEmpty {
            segments.append(initialTopic)
        }

        for (i, turn) in turns.enumerated() where i > 0 {
            let roleUpper = turn.role.uppercased()
            if roleUpper == "YOU" || roleUpper == "USER" {
                let snippet = cleanTopicSnippet(turn.content)
                if !snippet.isEmpty && !segments.contains(where: { isSimilarTopic($0, snippet) }) {
                    segments.append(snippet)
                    if segments.count >= 4 { break }
                }
            }
        }

        return segments.count > 1 ? segments : nil
    }

    private static func cleanTopicSnippet(_ text: String) -> String {
        let firstLine = text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clean = firstLine.replacingOccurrences(of: "^(/ai-sdlc|/plan|/goal|feat:|fix:|chore:)\\s*", with: "", options: .regularExpression)
        if clean.count > 35 {
            return String(clean.prefix(32)) + "…"
        }
        return clean
    }

    private static func isSimilarTopic(_ a: String, _ b: String) -> Bool {
        let la = a.lowercased(), lb = b.lowercased()
        return la == lb || la.contains(lb) || lb.contains(la)
    }

    /// The command History resume should type into a fresh pane: `resumeCommandOverride` when
    /// set, else the ordinary per-agent-kind resume command.
    public func effectiveResumeCommand(mode: AgentSessionMode = .local) -> String {
        resumeCommandOverride ?? AgentLaunchCommands.resume(kind: agentKind, sessionID: id, mode: mode)
    }

    @inlinable
    public func effectiveResumeCommand(claudeMode: ClaudeSessionMode) -> String {
        effectiveResumeCommand(mode: claudeMode)
    }

    /// Copies this record with a live placement/status attached, deriving the matching resume
    /// override. Used by `scanAll()` to enrich a transcript-derived record once a `claude
    /// agents --json` row matches it by session id.
    func withLivePlacement(_ placement: AgentSessionPlacement, status: String?, shortID: String? = nil) -> AgentSessionRecord {
        AgentSessionRecord(
            id: id, agentKind: agentKind, title: title, projectPath: projectPath, projectName: projectName,
            gitBranch: gitBranch, modelName: modelName, messageCount: messageCount, updatedAt: updatedAt,
            firstPrompt: firstPrompt, latestTurns: latestTurns, transcriptPath: transcriptPath,
            worktreeAvailable: worktreeAvailable, placement: placement, liveStatus: status,
            resumeCommandOverride: AgentSessionRecord.resumeOverride(placement: placement, sessionID: id, shortID: shortID),
            surfaceTag: surfaceTag,
            topicSegments: topicSegments,
            usage: usage
        )
    }

    func withSurfaceTag(_ tag: String) -> AgentSessionRecord {
        AgentSessionRecord(
            id: id, agentKind: agentKind, title: title, projectPath: projectPath, projectName: projectName,
            gitBranch: gitBranch, modelName: modelName, messageCount: messageCount, updatedAt: updatedAt,
            firstPrompt: firstPrompt, latestTurns: latestTurns, transcriptPath: transcriptPath,
            worktreeAvailable: worktreeAvailable, placement: placement, liveStatus: liveStatus,
            resumeCommandOverride: resumeCommandOverride, surfaceTag: tag, topicSegments: topicSegments, usage: usage
        )
    }

    /// `nil` for `.local`/`.remoteControl` — both resolve through the ordinary
    /// `agentKind.resumeCommand`/`ClaudeSessionMode` path already.
    fileprivate static func resumeOverride(placement: AgentSessionPlacement, sessionID: String, shortID: String?) -> String? {
        switch placement {
        // `--teleport`, not `--cloud <id>`: attaching to an existing cloud session with
        // `--cloud` only works together with `-p` (it posts one message and exits). Teleport
        // pulls the session and its branch into this pane, which is what a resume should do.
        case .cloud: return "claude --teleport \(sessionID)"
        // `attach` takes the short id that `claude agents --json` lists as `id`; on 2.1.358 it is
        // the first 8 characters of the session id. The CLI reads a line with the full id as a
        // prompt and starts a new conversation.
        case .background: return "claude attach \(shortID ?? String(sessionID.prefix(8)))"
        case .local, .remoteControl, .vscode: return nil
        }
    }
}

/// One row from `claude agents --json`. Sendable value copied out of the actor-isolated scan.
struct LiveClaudeAgentEntry: Sendable {
    let sessionId: String
    let kind: String
    let cwd: String?
    let name: String?
    let status: String?
    let startedAt: Date?
    /// The listing's `id`, what `claude attach` takes.
    var shortID: String? = nil

    /// `nil` for `"interactive"` (and any future/unrecognized kind) — a plain local session is
    /// already fully covered by `scanClaude()`'s transcript walk, so merging it in here would
    /// only risk a duplicate row if id-matching ever missed.
    var placement: AgentSessionPlacement? {
        switch kind {
        case "cloud": return .cloud
        case "background": return .background
        case "remote-control": return .remoteControl
        default: return nil
        }
    }

    /// Builds a standalone record for a live session with no matching local transcript — the
    /// normal case for `.cloud` (the transcript lives in the cloud container, not on this
    /// disk) and possible for `.background`/`.remote-control` right after launch, before the
    /// first transcript write lands.
    func makeSyntheticRecord(placement: AgentSessionPlacement) -> AgentSessionRecord {
        let resolvedCwd = cwd?.isEmpty == false ? cwd! : FileManager.default.homeDirectoryForCurrentUser.path
        let projectName = (resolvedCwd as NSString).lastPathComponent
        let resolvedTitle = (name?.isEmpty == false ? name! : nil) ?? "Claude Session \(sessionId.prefix(8))"
        return AgentSessionRecord(
            id: sessionId,
            agentKind: .claudeCode,
            title: String(resolvedTitle.prefix(120)),
            projectPath: resolvedCwd,
            projectName: projectName.isEmpty ? "Home" : projectName,
            // Unknown from this source — `claude agents --json` reports process/liveness
            // state, not transcript contents. `0` (not the file-based scanners' real count) is
            // the honest value here, not a stand-in for "empty conversation".
            messageCount: 0,
            updatedAt: startedAt ?? Date(),
            firstPrompt: "",
            transcriptPath: placement == .cloud ? "cloud://\(sessionId)" : "",
            worktreeAvailable: FileManager.default.fileExists(atPath: resolvedCwd),
            placement: placement,
            liveStatus: status,
            resumeCommandOverride: AgentSessionRecord.resumeOverride(placement: placement, sessionID: sessionId, shortID: shortID)
        )
    }
}

/// Background actor that scans local JSONL transcripts from Claude Code,
/// Antigravity CLI, and Codex CLI to provide a unified history view.
public actor AgentHistoryScanner {
    public static let shared = AgentHistoryScanner()

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let claudeStore = home.appendingPathComponent(".claude/projects")
    private static let antigravityStore = home.appendingPathComponent(".gemini/antigravity-cli")
    private static let codexStore = home.appendingPathComponent(".codex")
    private static let copilotStore = home.appendingPathComponent(".copilot")
    private static let vscodeStores = [
        home.appendingPathComponent("Library/Application Support/Code/User/workspaceStorage"),
        home.appendingPathComponent("Library/Application Support/Code - Insiders/User/workspaceStorage")
    ]

    /// Observe directories so WAL commits, atomic replacements, and new files trigger scans.
    package static var sourceDirectories: [String] {
        AgentProviderRegistry.all
            .flatMap(\.historyStoreRelativePaths)
            .map { home.appendingPathComponent($0).path }
            + vscodeStores.map(\.path)
    }

    /// How many trailing lines/events of a transcript to scan for the "latest turns" preview.
    static let turnScanWindow = 60
    /// How many of the most recent turns to keep once found.
    static let maxLatestTurns = 10
    /// Max characters kept per turn — enough to actually convey what happened, not just a
    /// fragment (the card preview clips visually with lineLimit; this only bounds memory/copy size).
    static let turnContentLimit = 800
    /// Sessions written to the FTS index per transaction during a scan: bounds how many full
    /// transcripts a first scan holds in memory at once, while still batching the writes.
    static let indexBatchSize = 50

    struct FileStamp: Equatable, Sendable {
        let mtime: Date
        let size: Int
    }

    struct FileCacheEntry: Sendable {
        let mtime: Date
        let size: Int
        let record: AgentSessionRecord
    }

    /// Finds the first file matching `name` anywhere under `directory`, without assuming a
    /// fixed nesting depth — used so a vendor's on-disk layout change (CLI vs IDE build, a
    /// future schema bump) doesn't silently stop this scanner from finding sessions.
    static func findFile(named name: String, under directory: URL) -> URL? {
        // No .skipsHiddenFiles: the real data lives under dot-prefixed dirs like
        // `.system_generated/logs/` — skipping hidden entries would miss it entirely.
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            return url
        }
        return nil
    }

    /// Half of agy's sessions have no transcript, and walking their folders on each scan took
    /// seconds. `nothingToRead` remembers those until something is added to the folder.
    static func antigravityTranscript(in sessionDir: URL, nothingToRead: inout [String: FileStamp]) -> URL? {
        let usual = sessionDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        if FileManager.default.fileExists(atPath: usual.path) { return usual }
        guard let mtime = try? sessionDir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        let stamp = FileStamp(mtime: mtime, size: 0)
        if nothingToRead[sessionDir.path] == stamp { return nil }
        let found = findFile(named: "transcript.jsonl", under: sessionDir)
        nothingToRead[sessionDir.path] = found == nil ? stamp : nil
        return found
    }

    /// Same rationale as `findFile` above — recursively collects every file under `directory`
    /// whose name matches `predicate`, without assuming a fixed nesting depth.
    static func findFiles(matching predicate: (String) -> Bool, under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }
        var results: [URL] = []
        for case let url as URL in enumerator where predicate(url.lastPathComponent) {
            results.append(url)
        }
        return results
    }

    /// Reads non-empty line data slices from a file URL using memory-mapped Data,
    /// avoiding full-file String allocation and redundant UTF-8 re-encoding.
    static func readJSONLLines(from fileURL: URL) -> (lines: [Data], fileSize: Int)? {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe), !data.isEmpty else { return nil }
        let lines = trimmedLines(data)
        guard !lines.isEmpty else { return nil }
        return (lines, data.count)
    }

    /// Foundation's JSON parser materializes a single record, so cap that one-record working set
    /// while keeping the file itself streamed. Oversized records fail the scan; callers retain a
    /// prior cached record and retry on the next metadata change instead of truncating history.
    static let maxJSONLRecordBytes = 16 * 1024 * 1024

    enum JSONLReadError: Error { case oversizedRecord(Int), invalidRecord }

    @discardableResult
    static func forEachJSONLLine(
        from fileURL: URL,
        _ body: (Data, Int) throws -> Void
    ) throws -> (lineCount: Int, fileSize: Int) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var pending = Data()
        var consumed = 0
        var cursor = 0
        var totalBytes = 0
        var lineCount = 0
        var eof = false

        func emit(_ range: Range<Int>) throws {
            guard range.count <= Self.maxJSONLRecordBytes else { throw JSONLReadError.oversizedRecord(range.count) }
            let line = Data(pending[range])
            guard let trimmed = trimmedLines(line).first else { return }
            try body(trimmed, lineCount)
            lineCount += 1
        }

        while !eof {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            eof = chunk.isEmpty
            totalBytes += chunk.count
            pending.append(chunk)
            while cursor < pending.count {
                if pending[cursor] == UInt8(ascii: "\n") {
                    try emit(consumed..<cursor)
                    consumed = cursor + 1
                }
                cursor += 1
            }
            let unfinished = pending.count - consumed
            guard unfinished <= Self.maxJSONLRecordBytes else { throw JSONLReadError.oversizedRecord(unfinished) }

            if eof, consumed < pending.count {
                try emit(consumed..<pending.count)
                consumed = pending.count
            }
            if consumed > 0 {
                pending.removeSubrange(0..<consumed)
                cursor -= consumed
                consumed = 0
            }
        }
        return (lineCount, totalBytes)
    }

    /// Live-tail variant: the complete lines appended since `fromOffset`, plus the offset to pass
    /// next time. A trailing line with no newline yet is held back (the writer is mid-append), so
    /// `endOffset` stops after the last newline. nil = unreadable, or the file shrank below
    /// `fromOffset` (truncated/replaced) — the caller restarts from 0.
    public static func readJSONLLines(from fileURL: URL, fromOffset: Int) -> (lines: [Data], endOffset: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), Int(size) >= fromOffset else { return nil }
        guard Int(size) > fromOffset else { return ([], fromOffset) }
        try? handle.seek(toOffset: UInt64(fromOffset))
        guard let chunk = try? handle.readToEnd(),
              let lastNewline = chunk.lastIndex(of: UInt8(ascii: "\n")) else { return ([], fromOffset) }
        let complete = chunk[chunk.startIndex...lastNewline]
        return (trimmedLines(Data(complete)), fromOffset + complete.count)
    }

    private static func trimmedLines(_ data: Data) -> [Data] {
        let rawSlices = data.split(separator: UInt8(ascii: "\n"))
        var lines: [Data] = []
        lines.reserveCapacity(rawSlices.count)
        for slice in rawSlices {
            var start = slice.startIndex
            var end = slice.endIndex
            while start < end && (slice[start] == 0x20 || slice[start] == 0x09 || slice[start] == 0x0D) {
                start += 1
            }
            while end > start && (slice[end - 1] == 0x20 || slice[end - 1] == 0x09 || slice[end - 1] == 0x0D) {
                end -= 1
            }
            if start < end {
                lines.append(slice[start..<end])  // a slice of the mapped file, no copy
            }
        }
        return lines
    }

    private var cachedRecords: [AgentSessionRecord] = []
    private let cloudSessionStore: ClaudeCloudSessionStore
    private var fileCache: [String: FileCacheEntry] = [:]
    /// VS Code chats nobody wrote in, and agy sessions without a transcript.
    private var nothingToRead: [String: FileStamp] = [:]
    private var lastScanAt: Date = .distantPast
    private let ftsIndex: AgentHistoryFTSIndex
    private let scanOperation: (@Sendable () async -> [AgentSessionRecord])?
    #if canImport(SQLite3)
    private struct CopilotStoreStamp: Equatable {
        let modifiedAt: Date?
        let size: Int?
        let walModifiedAt: Date?
        let walSize: Int?

        init(_ url: URL) {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            let db = try? url.resourceValues(forKeys: keys)
            let wal = try? URL(fileURLWithPath: url.path + "-wal").resourceValues(forKeys: keys)
            modifiedAt = db?.contentModificationDate
            size = db?.fileSize
            walModifiedAt = wal?.contentModificationDate
            walSize = wal?.fileSize
        }
    }

    private var copilotCache: (stamp: CopilotStoreStamp, records: [AgentSessionRecord])?
    #endif
    public static let didUpdateNotification = Notification.Name("KouenAgentHistoryDidUpdate")

    private var inFlightScanTask: Task<[AgentSessionRecord], Never>?
    private var inFlightScanID: UUID?

    public init(
        ftsIndex: AgentHistoryFTSIndex = .shared,
        scanOperation: (@Sendable () async -> [AgentSessionRecord])? = nil
    ) {
        self.cloudSessionStore = ClaudeCloudSessionStore()
        self.ftsIndex = ftsIndex
        self.scanOperation = scanOperation
    }

    /// Returns cached records immediately if available (from memory or persisted SQLite index).
    /// If force is true, awaits a fresh scan.
    /// If stale (>5s) and not forced, returns cached data and triggers a rescan in the background.
    public func getOrScan(force: Bool = false) async -> [AgentSessionRecord] {
        if force {
            return await scanAll()
        }

        if cachedRecords.isEmpty {
            let entries = ftsIndex.loadCachedEntries()
            if !entries.isEmpty {
                for entry in entries {
                    fileCache[entry.transcriptPath] = FileCacheEntry(mtime: entry.mtime, size: entry.fileSize, record: entry.record)
                }
                cachedRecords = entries.map(\.record)
                lastScanAt = Date()
            }
        }

        if !cachedRecords.isEmpty {
            if Date().timeIntervalSince(lastScanAt) >= 5.0 {
                triggerBackgroundScan()
            }
            return cachedRecords
        }

        return await scanAll()
    }

    @discardableResult
    func triggerBackgroundScan() -> Task<[AgentSessionRecord], Never>? {
        guard inFlightScanTask == nil else { return nil }
        return startScan()
    }

    /// Scans all supported agent transcripts on disk.
    /// If a scan is already in progress, awaits the in-flight scan instead of returning stale data.
    public func scanAll() async -> [AgentSessionRecord] {
        if let existing = inFlightScanTask {
            return await existing.value
        }

        return await startScan().value
    }

    private func startScan() -> Task<[AgentSessionRecord], Never> {
        let id = UUID()
        inFlightScanID = id
        let task = Task { [weak self] () -> [AgentSessionRecord] in
            guard let self else { return [] }
            let results = await self.performScanAll()
            await self.finishScan(id: id)
            return results
        }
        inFlightScanTask = task
        return task
    }

    private func finishScan(id: UUID) {
        guard inFlightScanID == id else { return }
        inFlightScanTask = nil
        inFlightScanID = nil
    }

    private func performScanAll() async -> [AgentSessionRecord] {
        if let scanOperation {
            let results = await scanOperation()
            cachedRecords = results
            lastScanAt = Date()
            return results
        }
        if fileCache.isEmpty {
            let entries = ftsIndex.loadCachedEntries()
            for entry in entries {
                fileCache[entry.transcriptPath] = FileCacheEntry(mtime: entry.mtime, size: entry.fileSize, record: entry.record)
            }
        }

        async let claudeTask = scanClaude()
        async let antigravityTask = scanAntigravity()
        async let codexTask = scanCodex()
        async let copilotTask = scanCopilot()
        async let vscodeTask = scanVSCodeCopilotChat()
        async let liveClaudeTask = scanClaudeAgentsCLI()

        var results: [AgentSessionRecord] = []
        results.append(contentsOf: await claudeTask)
        results.append(contentsOf: await antigravityTask)
        results.append(contentsOf: await codexTask)
        results.append(contentsOf: await copilotTask)
        results.append(contentsOf: await vscodeTask)

        // Cloud sessions stay listed after their pane closes: remember every cloud row the live
        // scan sees and add the ones that aren't live right now as offline rows.
        let live = await liveClaudeTask
        let remembered = cloudSessionStore.remember(live)
        results = Self.mergeLivePlacements(
            results, live: live + ClaudeCloudSessionStore.offlineRows(remembered, excluding: live)
        )

        // Tagged after the scan, not in the parser, so the tag is never written to the history cache.
        results = await ClaudeSessionOriginStore.shared.tagged(results)

        results.sort { $0.updatedAt > $1.updatedAt }
        cachedRecords = results
        lastScanAt = Date()

        // Prune ghost sessions from SQLite and in-memory fileCache inside a single transaction
        var seenPaths = Set<String>()
        for record in results {
            if !record.transcriptPath.isEmpty && !record.transcriptPath.hasPrefix("cloud://") {
                seenPaths.insert(record.transcriptPath)
            }
        }
        ftsIndex.pruneMissingSessions(validTranscriptPaths: seenPaths)
        fileCache = fileCache.filter { seenPaths.contains($0.key) }

        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)

        return results
    }

    /// Matches `live` rows onto `records` by session id, enriching the match in place; a
    /// `.cloud`/`.background`/`.remote-control` row with no local transcript match (the normal
    /// case for `.cloud`) becomes a new synthetic record instead. Order among unmatched
    /// entries doesn't matter — `scanAll()` re-sorts by `updatedAt` right after.
    static func mergeLivePlacements(_ records: [AgentSessionRecord], live: [LiveClaudeAgentEntry]) -> [AgentSessionRecord] {
        guard !live.isEmpty else { return records }
        // Built by hand rather than `Dictionary(uniqueKeysWithValues:)`, which traps on a
        // duplicate key — cross-scanner id collisions should never happen (each agent kind
        // draws ids from its own UUID/db-key namespace) but this must never crash on one.
        var byID: [String: AgentSessionRecord] = [:]
        var order: [String] = []
        for record in records {
            if byID[record.id] == nil { order.append(record.id) }
            byID[record.id] = record
        }

        for entry in live {
            guard let placement = entry.placement else { continue }
            if let existing = byID[entry.sessionId] {
                byID[entry.sessionId] = existing.withLivePlacement(placement, status: entry.status, shortID: entry.shortID)
            } else {
                byID[entry.sessionId] = entry.makeSyntheticRecord(placement: placement)
                order.append(entry.sessionId)
            }
        }
        return order.compactMap { byID[$0] }
    }

    // MARK: - Claude Code Scanner

    public func scanClaude() async -> [AgentSessionRecord] {
        let claudeProjectsDir = Self.claudeStore
        guard FileManager.default.fileExists(atPath: claudeProjectsDir.path) else { return [] }

        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var toIndex: [AgentHistoryFTSIndex.SessionIndexItem] = []
        guard let projectFolders = try? FileManager.default.contentsOfDirectory(atPath: claudeProjectsDir.path) else {
            return []
        }

        for folder in projectFolders {
            if folder.hasPrefix(".") { continue }
            let folderURL = claudeProjectsDir.appendingPathComponent(folder)
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: folderURL.path) else { continue }

            for file in files where file.hasSuffix(".jsonl") {
                let fileURL = folderURL.appendingPathComponent(file)
                let path = fileURL.path

                let rv = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if let rv,
                   let mtime = rv.contentModificationDate,
                   let size = rv.fileSize,
                   let cached = fileCache[path],
                   cached.mtime == mtime && cached.size == size {
                    if !ftsIndex.needsReindex(sessionID: cached.record.id, mtime: mtime, fileSize: size) {
                        records.append(cached.record)
                        continue
                    }
                }

                if toIndex.count >= Self.indexBatchSize { ftsIndex.indexSessionsBatch(toIndex); toIndex.removeAll(keepingCapacity: true) }
                if let record = autoreleasepool(invoking: { Self.parseClaudeTranscript(fileURL: fileURL, toIndex: &toIndex) }) {
                    if let rv,
                       let mtime = rv.contentModificationDate,
                       let size = rv.fileSize {
                        fileCache[path] = FileCacheEntry(mtime: mtime, size: size, record: record)
                        toSave.append(CachedSessionEntry(record: record, mtime: mtime, fileSize: size))
                    }
                    records.append(record)
                } else if let cached = fileCache[path] {
                    records.append(cached.record)
                }
            }
        }
        if !toIndex.isEmpty {
            ftsIndex.indexSessionsBatch(toIndex)
        }
        if !toSave.isEmpty {
            ftsIndex.saveRecordsBatch(toSave)
        }
        return records
    }

    func parseClaudeTranscript(fileURL: URL) -> AgentSessionRecord? {
        var dummy: [AgentHistoryFTSIndex.SessionIndexItem] = []
        let rec = Self.parseClaudeTranscript(fileURL: fileURL, toIndex: &dummy)
        if !dummy.isEmpty {
            ftsIndex.indexSessionsBatch(dummy)
        }
        return rec
    }

    private static func parseClaudeTranscript(fileURL: URL, toIndex: inout [AgentHistoryFTSIndex.SessionIndexItem]) -> AgentSessionRecord? {
        let fileURL = URL(fileURLWithPath: fileURL.path)
        guard let lines = AgentHistoryJSONLSequence(url: fileURL, validateJSON: true) else { return nil }
        let dataSize = lines.fileSize

        let sessionID = fileURL.deletingPathExtension().lastPathComponent
        var cwd: String?
        var gitBranch: String?
        var firstPrompt: String?
        var timestamp: Date?
        var turns: [AgentHistoryTurn] = []

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackIso = ISO8601DateFormatter()

        let messageCount = lines.count

        // 1. Scan prefix for metadata, model name, and first prompt
        for line in lines.prefix(40) {
            guard let json = historyJSONObject(line) else {
                continue
            }

            if cwd == nil, let c = json["cwd"] as? String { cwd = c }
            if gitBranch == nil, let b = json["gitBranch"] as? String { gitBranch = b }

            if let tsStr = json["timestamp"] as? String, timestamp == nil {
                timestamp = isoFormatter.date(from: tsStr) ?? fallbackIso.date(from: tsStr)
            }

            if let msg = json["message"] as? [String: Any] {
                let role = (msg["role"] as? String)?.lowercased() ?? ""
                if role == "user" && firstPrompt == nil {
                    firstPrompt = ClaudeTranscriptLine.humanText(ClaudeTranscriptLine.messageText(msg), isUser: true)
                }
            }
            if cwd != nil && firstPrompt != nil { break }
        }

        // 2. Scan suffix for latest turns
        for (lineIndex, line) in lines.enumerated() where lineIndex >= max(0, messageCount - Self.turnScanWindow) {
            guard let json = historyJSONObject(line),
                  let msg = json["message"] as? [String: Any] else {
                continue
            }

            let role = (msg["role"] as? String)?.lowercased() ?? ""
            if let trimmed = ClaudeTranscriptLine.humanText(ClaudeTranscriptLine.messageText(msg), isUser: role == "user") {
                let turnRole = (role == "user") ? "YOU" : "AGENT"
                if turns.count >= Self.maxLatestTurns { turns.removeFirst() }
                let path = (json["cwd"] as? String) ?? cwd ?? Self.home.path
                turns.append(AgentHistoryTurn(role: turnRole, content: String(trimmed.prefix(Self.turnContentLimit)),
                                              projectPath: path))
            }
        }

        #if !canImport(CryptoKit)
        guard let transcriptSpool = try? AgentHistoryTranscriptSpool() else { return nil }
        var hasTranscriptText = false
        func appendTranscript(_ text: String) throws {
            if hasTranscriptText { try transcriptSpool.append("\n") }
            try transcriptSpool.append(text)
            hasTranscriptText = true
        }
        var filesEdited: Set<String> = []
        var toolsCalled: Set<String> = []

        // Extract full conversation text, tools, and edited files across all lines
        for line in lines {
            guard let json = historyJSONObject(line),
                  let msg = json["message"] as? [String: Any] else {
                continue
            }
            if let contentStr = msg["content"] as? String {
                let clean = contentStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { do { try appendTranscript(clean) } catch { return nil } }
            } else if let contentArr = msg["content"] as? [[String: Any]] {
                for item in contentArr {
                    if let type = item["type"] as? String {
                        if type == "text", let text = item["text"] as? String {
                            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty { do { try appendTranscript(clean) } catch { return nil } }
                        } else if type == "tool_use" {
                            if let name = item["name"] as? String, !name.isEmpty {
                                toolsCalled.insert(name)
                            }
                            if let input = item["input"] as? [String: Any] {
                                for key in ["file_path", "path", "filePath", "TargetFile"] {
                                    if let pathStr = input[key] as? String, !pathStr.isEmpty {
                                        filesEdited.insert((pathStr as NSString).lastPathComponent)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        #else
        let filesEdited: Set<String> = []
        let toolsCalled: Set<String> = []
        #endif

        let finalCwd = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        let projectName = (finalCwd as NSString).lastPathComponent
        let title = firstPrompt?.components(separatedBy: .newlines).first(where: { !$0.isEmpty }) ?? "Claude Session \(sessionID.prefix(8))"
        let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? timestamp ?? Date()
        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? dataSize

        let topicSegments = AgentSessionRecord.detectTopicSegments(title: title, firstPrompt: firstPrompt ?? "", turns: turns)
        let allFilesEdited = filesEdited.joined(separator: " ")

        #if canImport(CryptoKit)
        let fallbackSpool: AgentHistoryTranscriptSpool? = nil
        #else
        let fallbackSpool: AgentHistoryTranscriptSpool? = transcriptSpool
        #endif

        toIndex.append(
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: sessionID,
                transcriptPath: fileURL.path,
                mtime: modDate,
                fileSize: fileSize,
                title: title,
                firstPrompt: firstPrompt ?? "",
                latestTurnsText: turns.map(\.content).joined(separator: "\n"),
                fullTranscript: "",
                transcriptSpool: fallbackSpool,
                gitBranch: gitBranch,
                repoName: projectName,
                agentName: AgentKind.claudeCode.displayName,
                topicSegments: topicSegments,
                filesEdited: allFilesEdited,
                toolsCalled: toolsCalled.joined(separator: " ")
            )
        )

        #if canImport(CryptoKit)
        toIndex[toIndex.count - 1].incrementalJSONL = true
        toIndex[toIndex.count - 1].transcriptModifiedAt = modDate
        toIndex[toIndex.count - 1].projectPath = finalCwd
        #endif

        let (claudeModel, _, claudeUsage) = ClaudeTranscriptLine.meta(from: lines)
        guard lines.isValid else { toIndex.removeLast(); return nil }

        return AgentSessionRecord(
            id: sessionID,
            agentKind: .claudeCode,
            title: String(title.prefix(120)),
            projectPath: finalCwd,
            projectName: projectName.isEmpty ? "Home" : projectName,
            gitBranch: gitBranch,
            modelName: claudeModel,
            messageCount: messageCount,
            updatedAt: modDate,
            firstPrompt: firstPrompt ?? "",
            latestTurns: turns,
            transcriptPath: fileURL.path,
            worktreeAvailable: FileManager.default.fileExists(atPath: finalCwd),
            topicSegments: topicSegments,
            usage: claudeUsage
        )
    }

    /// Earlier cache rows lack per-turn directories. Read only the selected
    /// transcript for this metadata so startup can keep using the history cache.
    package static func recoverTurnProjects(for record: AgentSessionRecord) -> [AgentHistoryTurn]? {
        guard !record.latestTurns.isEmpty,
              record.latestTurns.contains(where: { $0.projectPath == nil }) else { return nil }

        let file = URL(fileURLWithPath: record.transcriptPath)
        guard file.pathExtension == "jsonl" else { return nil }
        var unusedIndexItems: [AgentHistoryFTSIndex.SessionIndexItem] = []
        let recovered: AgentSessionRecord?
        switch record.agentKind {
        case .claudeCode:
            recovered = parseClaudeTranscript(fileURL: file, toIndex: &unusedIndexItems)
        case .codex:
            recovered = parseCodexTranscript(fileURL: file, toIndex: &unusedIndexItems)
        default:
            return nil
        }
        guard let recovered, recovered.id == record.id else { return nil }
        return recovered.latestTurns
    }

    // MARK: - Live Claude Agents CLI ("claude agents --json")

    /// Resolve `claude`'s path the same way `GitHubCLIClient.cachedGhPath` already does: common install locations first (found via
    /// live-testing — the curl-installer default `~/.local/bin` isn't on a launchd-spawned
    /// process's PATH, so a bare `which` fallback alone would miss it), then `which claude`.
    /// Last resort is a login zsh's `whence -p claude`: the GUI app is launched with a minimal
    /// PATH, so npm/nvm installs are only reachable through the user's own shell profile, and
    /// `claude` is often a zsh *function* there, which `whence -p` sees through to the real
    /// binary (same probe `ClaudeAdapter.probeCommand` uses). Duplicated rather than shared
    /// because `KouenCore` can't depend on `KouenDaemon`, where the daemon's copy lives.
    private static let cachedClaudePath: String? = {
        let home = NSHomeDirectory()
        let paths = [
            home + "/.local/bin/claude",
            home + "/.claude/local/claude",   // `claude migrate-installer` location
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        if let found = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            return found
        }
        if let path = AgentHistoryScanner.firstOutputLine(of: "/usr/bin/which", ["claude"]) { return path }
        if FileManager.default.fileExists(atPath: "/bin/zsh") {
            return AgentHistoryScanner.firstOutputLine(of: "/bin/zsh", ["-lic", "whence -p claude"])
        }
        return nil
    }()

    /// First stdout line of a short probe command, only if it names an existing file.
    private static func firstOutputLine(of executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // A login shell sources the user's whole profile; never let a slow/odd rc wedge the scan.
        let timeoutWork = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + AgentHistoryScanner.liveListTimeout, execute: timeoutWork)
        defer { timeoutWork.cancel() }
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let path = String(data: data, encoding: .utf8)?
                      .split(separator: "\n").last.map({ $0.trimmingCharacters(in: .whitespaces) }),
                  !path.isEmpty, FileManager.default.fileExists(atPath: path)
            else { return nil }
            return path
        } catch {
            return nil
        }
    }

    /// Ceiling on the `claude agents --json` call — it's normally near-instant (a local query
    /// against the CLI's own session registry), but must never be allowed to wedge this actor
    /// if `claude` hangs (e.g. a stuck auth/network check for a cloud session).
    private static let liveListTimeout: TimeInterval = 5

    /// Live sessions `claude` itself currently knows about — interactive, background, cloud,
    /// and remote-control-enabled. Best-effort: `[]` (never throws) if `claude` isn't
    /// installed, isn't logged in, prints something this can't parse, or times out. Callers
    /// merge this into the transcript-derived records rather than trusting it alone, since it
    /// has no prompt/turn content — only enough to say *where* a session is running.
    ///
    /// Not `public`: `LiveClaudeAgentEntry` is internal, and nothing outside `scanAll()` (same
    /// file) needs this directly — everything else consumes the merged `AgentSessionRecord`.
    func scanClaudeAgentsCLI() async -> [LiveClaudeAgentEntry] {
        guard let claudePath = Self.cachedClaudePath else { return [] }
        let result = await ProcessRunner.runAsync(executable: claudePath, arguments: ["agents", "--json"],
                                                  timeout: Self.liveListTimeout)
        guard result.isSuccess, !result.isTimedOut, !result.stdoutWasTruncated else { return [] }
        return Self.parseLiveAgentsJSON(Data(result.stdout.utf8))
    }

    /// `claude agents --json` prints an array of `{pid?, cwd?, kind, startedAt?, sessionId,
    /// name?, status?}`. Only `kind`/`sessionId` are treated as required — everything else is
    /// read defensively so an unrecognized/future field shape degrades to a sparser record
    /// instead of dropping the whole row.
    static func parseLiveAgentsJSON(_ data: Data) -> [LiveClaudeAgentEntry] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return array.compactMap { obj in
            guard let sessionId = obj["sessionId"] as? String, let kind = obj["kind"] as? String else { return nil }
            let startedAt = (obj["startedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            return LiveClaudeAgentEntry(
                sessionId: sessionId,
                kind: kind,
                cwd: obj["cwd"] as? String,
                name: obj["name"] as? String,
                status: obj["status"] as? String,
                startedAt: startedAt,
                shortID: obj["id"] as? String
            )
        }
    }

    // MARK: - Antigravity Scanner

    public static func decodeWorkspaceURI(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var uriString: String?
        if trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = array.first {
            uriString = first
        } else if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            uriString = String(trimmed.dropFirst().dropLast())
        } else {
            uriString = trimmed
        }

        guard let uri = uriString, !uri.isEmpty else { return nil }

        if uri.hasPrefix("file://") {
            if let url = URL(string: uri) {
                return url.path
            }
            let withoutScheme = String(uri.dropFirst("file://".count))
            return withoutScheme.removingPercentEncoding ?? withoutScheme
        }
        return uri.removingPercentEncoding ?? uri
    }

    public static func antigravitySurfaceTag(
        appDataDir: String,
        projectID: String,
        placement: AgentSessionPlacement
    ) -> String {
        if placement == .remoteControl {
            return "Web"
        }
        if appDataDir == "antigravity" {
            return "2.0"
        }
        if !projectID.isEmpty && projectID != "default-cli-project" {
            return "IDE"
        }
        return "CLI"
    }

    private static let antigravityDateLock = NSLock()
    nonisolated(unsafe) private static let antigravityISOWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let antigravityISOBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let antigravityDateFormats: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss.SSSSSSXXXXX",
        "yyyy-MM-dd HH:mm:ss.SSSSSSZZZZZ",
        "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX",
        "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZZZZZ",
        "yyyy-MM-dd HH:mm:ss.SSSXXXXX",
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
        "yyyy-MM-dd HH:mm:ssZZZZZ",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm:ssXXXXX",
        "yyyy-MM-dd'T'HH:mm:ss"
    ].map { format in
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = format
        return df
    }

    private static func parseAntigravityDate(_ raw: String?) -> Date {
        guard let raw, !raw.isEmpty else { return Date.distantPast }
        if raw.hasPrefix("0001-") || raw.hasPrefix("0000-") {
            return Date.distantPast
        }
        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        antigravityDateLock.lock()
        defer { antigravityDateLock.unlock() }

        if let d = antigravityISOWithFrac.date(from: normalized) ?? antigravityISOWithFrac.date(from: raw) {
            if d.timeIntervalSince1970 < 946684800 { return Date.distantPast }
            return d
        }
        if let d = antigravityISOBasic.date(from: normalized) ?? antigravityISOBasic.date(from: raw) {
            if d.timeIntervalSince1970 < 946684800 { return Date.distantPast }
            return d
        }
        for df in antigravityDateFormats {
            if let d = df.date(from: raw) ?? df.date(from: normalized) {
                if d.timeIntervalSince1970 < 946684800 { return Date.distantPast }
                return d
            }
        }
        return Date.distantPast
    }

    /// One History turn from an agy transcript event: the user's request, or the agent's reply. A
    /// reply with no text (agy often answers with tool calls only) becomes "tool: first arg", so a
    /// session where the agent only ran commands doesn't look like it never answered.
    static func antigravityTurn(_ json: [String: Any]) -> (role: String, text: String)? {
        let type = json["type"] as? String ?? ""
        var text = json["content"] as? String ?? ""
        switch type {
        case "USER_INPUT":
            if let start = text.range(of: "<USER_REQUEST>"), let end = text.range(of: "</USER_REQUEST>") {
                text = String(text[start.upperBound..<end.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : ("YOU", text)
        case "PLANNER_RESPONSE":
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty, let calls = json["tool_calls"] as? [[String: Any]] {
                text = calls.compactMap { call -> String? in
                    guard let name = call["name"] as? String else { return nil }
                    // args values are JSON-encoded strings ("\"git status\""); show the first one bare.
                    let arg = (call["args"] as? [String: Any])?.values.compactMap { $0 as? String }.first?
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    return arg.map { "→ \(name): \($0.prefix(120))" } ?? "→ \(name)"
                }.joined(separator: "\n")
            }
            return text.isEmpty ? nil : ("AGENT", text)
        default:
            return nil
        }
    }

    /// Appends a turn, folding a run of tool-only agent turns ("→ …") into one so a long command
    /// sequence doesn't push the user's request out of the last `maxLatestTurns`.
    static func appendTurn(_ turns: inout [AgentHistoryTurn], role: String, text: String) {
        let content = String(text.prefix(turnContentLimit))
        if let last = turns.last, last.role == role, last.content.hasPrefix("→ "), content.hasPrefix("→ ") {
            let lines = (last.content + "\n" + content).split(separator: "\n").suffix(4)
            turns[turns.count - 1] = AgentHistoryTurn(role: role, content: lines.joined(separator: "\n"))
            return
        }
        if turns.count >= maxLatestTurns { turns.removeFirst() }
        turns.append(AgentHistoryTurn(role: role, content: content))
    }

    #if canImport(SQLite3)
    public static func readAntigravitySummaries(
        dbPath: String,
        brainDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil
    ) -> [AgentSessionRecord] {
        var dummy: [String: FileCacheEntry] = [:]
        var nothingToRead: [String: FileStamp] = [:]
        return readAntigravitySummaries(
            dbPath: dbPath, brainDir: brainDir, ftsIndex: ftsIndex, fileCache: &dummy, nothingToRead: &nothingToRead
        ) ?? []
    }

    static func readAntigravitySummaries(
        dbPath: String,
        brainDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil,
        fileCache: inout [String: FileCacheEntry],
        nothingToRead: inout [String: FileStamp]
    ) -> [AgentSessionRecord]? {
        guard let db = AgentStoreReader.open(dbPath) else { return nil }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = """
        SELECT conversation_id, title, preview, step_count, last_modified_time,
               workspace_uris, project_id, parent_conversation_id, app_data_dir,
               last_user_input_time
        FROM conversation_summaries
        WHERE parent_conversation_id = '' OR parent_conversation_id IS NULL
        ORDER BY last_modified_time DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var toIndex: [AgentHistoryFTSIndex.SessionIndexItem] = []

        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            defer { stepResult = sqlite3_step(stmt) }
            guard let convIDCStr = sqlite3_column_text(stmt, 0) else { continue }
            let conversationID = String(cString: convIDCStr)
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let preview = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let stepCount = Int(sqlite3_column_int(stmt, 3))
            let lastModifiedTime = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            let workspaceURIs = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let projectID = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
            let appDataDir = sqlite3_column_text(stmt, 8).map { String(cString: $0) } ?? ""

            let modDate = parseAntigravityDate(lastModifiedTime)
            let tag = antigravitySurfaceTag(appDataDir: appDataDir, projectID: projectID, placement: .local)
            let resumeOverride = (tag == "2.0") ? "open -a Antigravity" : nil
            let finalPath = decodeWorkspaceURI(workspaceURIs) ?? FileManager.default.homeDirectoryForCurrentUser.path
            let projectName = (finalPath as NSString).lastPathComponent

            var firstPrompt: String = preview.isEmpty ? title : preview
            var turns: [AgentHistoryTurn] = []
            #if canImport(CryptoKit)
            let transcriptSpool: AgentHistoryTranscriptSpool? = nil
            #else
            var transcriptSpool: AgentHistoryTranscriptSpool?
            #endif
            var transcriptPath: String = dbPath
            var fileSize: Int = 0
            var messageCount = stepCount
            var latestUsage: AgentUsage?
            var detectedModel: String?

            let sessionDir = brainDir.appendingPathComponent(conversationID)
            let transcriptURL = antigravityTranscript(in: sessionDir, nothingToRead: &nothingToRead)
            if let transcriptURL {
                transcriptPath = transcriptURL.path
                if let rv = try? transcriptURL.resourceValues(forKeys: [.fileSizeKey]), let size = rv.fileSize {
                    fileSize = size
                }
            }

            if let cached = fileCache[transcriptPath],
               cached.record.id == conversationID,
               cached.mtime == modDate && cached.size == fileSize {
                if let ftsIndex = ftsIndex {
                    if !ftsIndex.needsReindex(sessionID: conversationID, mtime: modDate, fileSize: fileSize) {
                        records.append(cached.record)
                        continue
                    }
                } else {
                    records.append(cached.record)
                    continue
                }
            }

            if let transcriptURL {
                func preserveCachedRecord() {
                    if let cached = fileCache[transcriptPath], cached.record.id == conversationID {
                        records.append(cached.record)
                    }
                }

                guard let lines = AgentHistoryJSONLSequence(url: transcriptURL, validateJSON: true) else {
                    preserveCachedRecord()
                    continue
                }
                messageCount = max(messageCount, lines.count)
                var promptFound = false
                #if !canImport(CryptoKit)
                guard let spool = try? AgentHistoryTranscriptSpool() else {
                    preserveCachedRecord()
                    continue
                }
                var hasTranscriptText = false
                var spoolFailed = false
                #endif

                for line in lines {
                    guard let json = historyJSONObject(line), let (role, trimmed) = antigravityTurn(json) else {
                        continue
                    }
                    #if !canImport(CryptoKit)
                    do {
                        if hasTranscriptText { try spool.append("\n") }
                        try spool.append(trimmed)
                        hasTranscriptText = true
                    } catch {
                        spoolFailed = true
                        break
                    }
                    #endif
                    if role == "YOU" && !promptFound {
                        firstPrompt = trimmed
                        promptFound = true
                    }
                    appendTurn(&turns, role: role, text: trimmed)
                }

                #if !canImport(CryptoKit)
                if spoolFailed {
                    preserveCachedRecord()
                    continue
                }
                if hasTranscriptText { transcriptSpool = spool }
                #endif
                let agMeta = AntigravityTranscriptLine.meta(from: lines)
                guard lines.isValid else {
                    preserveCachedRecord()
                    continue
                }
                latestUsage = agMeta.usage
                detectedModel = agMeta.model
            }

            let resolvedTitle: String
            if !title.isEmpty {
                resolvedTitle = title
            } else if !firstPrompt.isEmpty {
                resolvedTitle = firstPrompt.components(separatedBy: .newlines).first(where: { !$0.isEmpty }) ?? firstPrompt
            } else {
                resolvedTitle = "Antigravity Session \(conversationID.prefix(8))"
            }

            if toIndex.count >= Self.indexBatchSize { ftsIndex?.indexSessionsBatch(toIndex); toIndex.removeAll(keepingCapacity: true) }
            toIndex.append(
                AgentHistoryFTSIndex.SessionIndexItem(
                    sessionID: conversationID,
                    transcriptPath: transcriptPath,
                    mtime: modDate,
                    fileSize: fileSize,
                    title: resolvedTitle,
                    firstPrompt: firstPrompt,
                    latestTurnsText: turns.map(\.content).joined(separator: "\n"),
                    fullTranscript: "\(resolvedTitle)\n\(firstPrompt)",
                    transcriptSpool: transcriptSpool,
                    gitBranch: nil,
                    repoName: projectName,
                    agentName: AgentKind.antigravity.displayName,
                    surfaceTag: tag,
                    topicSegments: nil,
                    filesEdited: "",
                    toolsCalled: ""
                )
            )

            #if canImport(CryptoKit)
            if transcriptPath.hasSuffix(".jsonl") {
                toIndex[toIndex.count - 1].incrementalJSONL = true
                toIndex[toIndex.count - 1].projectPath = finalPath
            }
            #endif

            let record = AgentSessionRecord(
                id: conversationID,
                agentKind: .antigravity,
                title: String(resolvedTitle.prefix(120)),
                projectPath: finalPath,
                projectName: projectName.isEmpty ? "Home" : projectName,
                gitBranch: nil,
                modelName: detectedModel ?? "Gemini",
                messageCount: messageCount,
                updatedAt: modDate,
                firstPrompt: firstPrompt,
                latestTurns: turns,
                transcriptPath: transcriptPath,
                worktreeAvailable: FileManager.default.fileExists(atPath: finalPath),
                placement: .local,
                liveStatus: nil,
                resumeCommandOverride: resumeOverride,
                surfaceTag: tag,
                usage: latestUsage
            )
            fileCache[transcriptPath] = FileCacheEntry(mtime: modDate, size: fileSize, record: record)
            records.append(record)
            toSave.append(CachedSessionEntry(record: record, mtime: modDate, fileSize: fileSize))
        }

        // A partial or failed read must not be treated as an authoritative empty scan.
        guard stepResult == SQLITE_DONE else { return nil }
        if !toIndex.isEmpty {
            ftsIndex?.indexSessionsBatch(toIndex)
        }
        if !toSave.isEmpty {
            ftsIndex?.saveRecordsBatch(toSave)
        }

        return records
    }
    #else
    public static func readAntigravitySummaries(
        dbPath: String,
        brainDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil
    ) -> [AgentSessionRecord] { [] }

    static func readAntigravitySummaries(
        dbPath: String,
        brainDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil,
        fileCache: inout [String: FileCacheEntry],
        nothingToRead: inout [String: FileStamp]
    ) -> [AgentSessionRecord]? { nil }
    #endif

    public func scanAntigravity() async -> [AgentSessionRecord] {
        let brainDir = Self.antigravityStore.appendingPathComponent("brain")
        let dbPath = Self.antigravityStore.appendingPathComponent("conversation_summaries.db").path

        return scanAntigravity(dbPath: dbPath, brainDir: brainDir)
    }

    func scanAntigravity(dbPath: String, brainDir: URL) -> [AgentSessionRecord] {
        if FileManager.default.fileExists(atPath: dbPath) {
            if let records = Self.readAntigravitySummaries(dbPath: dbPath, brainDir: brainDir, ftsIndex: ftsIndex, fileCache: &fileCache, nothingToRead: &nothingToRead) {
                return records
            }
            // A locked or temporarily unreadable vendor DB must not erase history on refresh.
            return ftsIndex.loadCachedEntries().map(\.record).filter { $0.agentKind == .antigravity }
        }

        guard FileManager.default.fileExists(atPath: brainDir.path) else { return [] }

        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var toIndex: [AgentHistoryFTSIndex.SessionIndexItem] = []
        guard let sessionFolders = try? FileManager.default.contentsOfDirectory(atPath: brainDir.path) else {
            return []
        }
        let subagentIDs = Self.antigravitySubagentIDs(dbPath: dbPath)

        for folder in sessionFolders {
            if folder.hasPrefix(".") || subagentIDs.contains(folder) { continue }
            let sessionDir = brainDir.appendingPathComponent(folder)
            guard let transcriptURL = Self.antigravityTranscript(in: sessionDir, nothingToRead: &nothingToRead) else { continue }
            let path = transcriptURL.path

            if let rv = try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               let mtime = rv.contentModificationDate,
               let size = rv.fileSize,
               let cached = fileCache[path],
               cached.mtime == mtime && cached.size == size {
                if !ftsIndex.needsReindex(sessionID: cached.record.id, mtime: mtime, fileSize: size) {
                    records.append(cached.record)
                    continue
                }
            }

            if toIndex.count >= Self.indexBatchSize { ftsIndex.indexSessionsBatch(toIndex); toIndex.removeAll(keepingCapacity: true) }
            if let record = autoreleasepool(invoking: { parseAntigravityTranscript(sessionID: folder, fileURL: transcriptURL, toIndex: &toIndex) }) {
                if let rv = try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                   let mtime = rv.contentModificationDate,
                   let size = rv.fileSize {
                    fileCache[path] = FileCacheEntry(mtime: mtime, size: size, record: record)
                    toSave.append(CachedSessionEntry(record: record, mtime: mtime, fileSize: size))
                }
                records.append(record)
            } else if let cached = fileCache[path] {
                records.append(cached.record)
            }
        }
        if !toIndex.isEmpty {
            ftsIndex.indexSessionsBatch(toIndex)
        }
        if !toSave.isEmpty {
            ftsIndex.saveRecordsBatch(toSave)
        }
        return records
    }

    func parseAntigravityTranscript(sessionID: String, fileURL: URL) -> AgentSessionRecord? {
        var dummy: [AgentHistoryFTSIndex.SessionIndexItem] = []
        let rec = parseAntigravityTranscript(sessionID: sessionID, fileURL: fileURL, toIndex: &dummy)
        if !dummy.isEmpty {
            ftsIndex.indexSessionsBatch(dummy)
        }
        return rec
    }

    func parseAntigravityTranscript(sessionID: String, fileURL: URL, toIndex: inout [AgentHistoryFTSIndex.SessionIndexItem]) -> AgentSessionRecord? {
        let fileURL = URL(fileURLWithPath: fileURL.path)
        guard let lines = AgentHistoryJSONLSequence(url: fileURL, validateJSON: true) else { return nil }
        let dataSize = lines.fileSize

        var firstPrompt: String?
        var projectPath: String?
        var turns: [AgentHistoryTurn] = []

        let messageCount = lines.count

        // 1. Scan prefix for first prompt, model, and project path
        for line in lines.prefix(40) {
            guard let json = historyJSONObject(line) else {
                continue
            }

            let type = json["type"] as? String ?? ""
            let content = json["content"] as? String ?? ""

            // Parse first user request
            if type == "USER_INPUT" && firstPrompt == nil {
                var clean = content
                if let rangeStart = clean.range(of: "<USER_REQUEST>"),
                   let rangeEnd = clean.range(of: "</USER_REQUEST>") {
                    clean = String(clean[rangeStart.upperBound..<rangeEnd.lowerBound])
                }
                firstPrompt = clean.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Detect project path from tool calls or file paths
            if projectPath == nil {
                if let toolCalls = json["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let params = (tc["args"] as? [String: Any]) ?? (tc["parameters"] as? [String: Any])
                        if let params {
                            if let cwd = params["Cwd"] as? String {
                                let stripped = cwd.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\n\r\t "))
                                projectPath = stripped
                                break
                            }
                            if let dir = params["SearchDirectory"] as? String {
                                let stripped = dir.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\n\r\t "))
                                projectPath = stripped
                                break
                            }
                            if let file = (params["TargetFile"] ?? params["AbsolutePath"]) as? String {
                                let stripped = file.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\n\r\t "))
                                projectPath = (stripped as NSString).deletingLastPathComponent
                                break
                            }
                        }
                    }
                }
            }
            if firstPrompt != nil && projectPath != nil { break }
        }

        // 2. Scan suffix for latest turns
        for (lineIndex, line) in lines.enumerated() where lineIndex >= max(0, messageCount - Self.turnScanWindow) {
            guard let json = historyJSONObject(line) else {
                continue
            }

            // Only the real conversation — GENERIC (tool output), SYSTEM_MESSAGE and CHECKPOINT
            // entries would otherwise show up (and get handed off) as "AGENT" turns.
            if let (role, displayContent) = Self.antigravityTurn(json) {
                Self.appendTurn(&turns, role: turnRole(role), text: displayContent)
            }
        }

        #if !canImport(CryptoKit)
        guard let transcriptSpool = try? AgentHistoryTranscriptSpool() else { return nil }
        var hasTranscriptText = false
        func appendTranscript(_ text: String) throws {
            if hasTranscriptText { try transcriptSpool.append("\n") }
            try transcriptSpool.append(text)
            hasTranscriptText = true
        }
        var filesEdited: Set<String> = []
        var toolsCalled: Set<String> = []

        for line in lines {
            guard let json = historyJSONObject(line) else {
                continue
            }
            let type = json["type"] as? String ?? ""
            let content = json["content"] as? String ?? ""
            if !content.isEmpty, type == "USER_INPUT" || type == "PLANNER_RESPONSE" {
                var clean = content
                if let rangeStart = clean.range(of: "<USER_REQUEST>"),
                   let rangeEnd = clean.range(of: "</USER_REQUEST>") {
                    clean = String(clean[rangeStart.upperBound..<rangeEnd.lowerBound])
                }
                let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { do { try appendTranscript(trimmed) } catch { return nil } }
            }
            if let toolCalls = json["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    if let name = tc["name"] as? String, !name.isEmpty {
                        toolsCalled.insert(name)
                    }
                    let params = (tc["args"] as? [String: Any]) ?? (tc["parameters"] as? [String: Any])
                    if let params {
                        for key in ["TargetFile", "AbsolutePath", "file_path", "path"] {
                            if let f = params[key] as? String, !f.isEmpty {
                                let stripped = f.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\n\r\t "))
                                filesEdited.insert((stripped as NSString).lastPathComponent)
                            }
                        }
                    }
                }
            }
        }

        #else
        let filesEdited: Set<String> = []
        let toolsCalled: Set<String> = []
        #endif

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let finalPath = projectPath ?? homePath
        let projectName = (finalPath as NSString).lastPathComponent
        let title = firstPrompt?.components(separatedBy: .newlines).first(where: { !$0.isEmpty }) ?? "\(AgentKind.antigravity.displayName) Session \(sessionID.prefix(8))"
        let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? dataSize

        let topicSegments = AgentSessionRecord.detectTopicSegments(title: title, firstPrompt: firstPrompt ?? "", turns: turns)
        let allFilesEdited = filesEdited.joined(separator: " ")

        #if canImport(CryptoKit)
        let fallbackSpool: AgentHistoryTranscriptSpool? = nil
        #else
        let fallbackSpool: AgentHistoryTranscriptSpool? = transcriptSpool
        #endif

        toIndex.append(
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: sessionID,
                transcriptPath: fileURL.path,
                mtime: modDate,
                fileSize: fileSize,
                title: title,
                firstPrompt: firstPrompt ?? "",
                latestTurnsText: turns.map(\.content).joined(separator: "\n"),
                fullTranscript: "",
                transcriptSpool: fallbackSpool,
                gitBranch: nil,
                repoName: projectName,
                agentName: AgentKind.antigravity.displayName,
                topicSegments: topicSegments,
                filesEdited: allFilesEdited,
                toolsCalled: toolsCalled.joined(separator: " ")
            )
        )

        #if canImport(CryptoKit)
        toIndex[toIndex.count - 1].incrementalJSONL = true
        toIndex[toIndex.count - 1].transcriptModifiedAt = modDate
        toIndex[toIndex.count - 1].projectPath = finalPath
        #endif

        let agMeta = AntigravityTranscriptLine.meta(from: lines)
        guard lines.isValid else { toIndex.removeLast(); return nil }
        let resolvedModel = agMeta.model ?? "Gemini"
        let latestUsage = agMeta.usage

        return AgentSessionRecord(
            id: sessionID,
            agentKind: .antigravity,
            title: String(title.prefix(120)),
            projectPath: finalPath,
            projectName: projectName.isEmpty ? "Home" : projectName,
            gitBranch: nil,
            modelName: resolvedModel,
            messageCount: messageCount,
            updatedAt: modDate,
            firstPrompt: firstPrompt ?? "",
            latestTurns: turns,
            transcriptPath: fileURL.path,
            worktreeAvailable: FileManager.default.fileExists(atPath: finalPath),
            topicSegments: topicSegments,
            usage: latestUsage
        )
    }

    private func turnRole(_ role: String) -> String {
        return role == "YOU" ? "YOU" : "AGENT"
    }

    // MARK: - Codex Scanner

    public static func codexSurfaceTag(filePath: String, placement: AgentSessionPlacement) -> String {
        if placement == .remoteControl {
            return "ChatGPT"
        }
        if filePath.contains("archived_sessions") {
            return "Archived"
        }
        return "CLI"
    }

    public static func readCodexRollouts(
        baseDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil
    ) -> [AgentSessionRecord] {
        var dummy: [String: FileCacheEntry] = [:]
        return readCodexRollouts(baseDir: baseDir, ftsIndex: ftsIndex, fileCache: &dummy)
    }

    static func readCodexRollouts(
        baseDir: URL,
        ftsIndex: AgentHistoryFTSIndex? = nil,
        fileCache: inout [String: FileCacheEntry]
    ) -> [AgentSessionRecord] {
        let activeDir = baseDir.appendingPathComponent("sessions")
        let archivedDir = baseDir.appendingPathComponent("archived_sessions")

        var searchDirs: [URL] = []
        if FileManager.default.fileExists(atPath: activeDir.path) { searchDirs.append(activeDir) }
        if FileManager.default.fileExists(atPath: archivedDir.path) { searchDirs.append(archivedDir) }
        if searchDirs.isEmpty && FileManager.default.fileExists(atPath: baseDir.path) {
            searchDirs.append(baseDir)
        }

        var rolloutFiles: [URL] = []
        for dir in searchDirs {
            rolloutFiles.append(contentsOf: findFiles(
                matching: { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") },
                under: dir
            ))
        }

        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var toIndex: [AgentHistoryFTSIndex.SessionIndexItem] = []

        for fileURL in rolloutFiles {
            let path = fileURL.path
            let rv = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = rv?.contentModificationDate ?? Date()
            let size = rv?.fileSize ?? 0

            if let cached = fileCache[path],
               cached.mtime == mtime && cached.size == size {
                if let ftsIndex = ftsIndex {
                    if !ftsIndex.needsReindex(sessionID: cached.record.id, mtime: mtime, fileSize: size) {
                        records.append(cached.record)
                        continue
                    }
                } else {
                    records.append(cached.record)
                    continue
                }
            }

            let tag = codexSurfaceTag(filePath: path, placement: .local)
            if toIndex.count >= Self.indexBatchSize { ftsIndex?.indexSessionsBatch(toIndex); toIndex.removeAll(keepingCapacity: true) }
            if let record = autoreleasepool(invoking: { parseCodexTranscript(fileURL: fileURL, surfaceTag: tag, ftsIndex: ftsIndex, toIndex: &toIndex) }) {
                fileCache[path] = FileCacheEntry(mtime: mtime, size: size, record: record)
                records.append(record)
                toSave.append(CachedSessionEntry(record: record, mtime: mtime, fileSize: size))
            } else if let cached = fileCache[path] {
                records.append(cached.record)
            }
        }

        if !toIndex.isEmpty {
            ftsIndex?.indexSessionsBatch(toIndex)
        }
        if !toSave.isEmpty {
            ftsIndex?.saveRecordsBatch(toSave)
        }
        return records
    }

    /// Codex's own `session_index.jsonl` only carries a thread name (title) per session, no
    /// actual messages — the real conversation lives in `~/.codex/sessions/**/rollout-*.jsonl`
    /// and `~/.codex/archived_sessions/**/rollout-*.jsonl`.
    public func scanCodex() async -> [AgentSessionRecord] {
        let codexDir = Self.codexStore
        guard FileManager.default.fileExists(atPath: codexDir.path) else { return [] }

        return Self.readCodexRollouts(baseDir: codexDir, ftsIndex: ftsIndex, fileCache: &fileCache)
    }

    /// A Codex `AGENTS.md`/environment prelude gets injected as the first `user`-role message
    /// in every rollout — never the actual thing the person asked. Recognize and skip it so
    /// `firstPrompt`/`title` reflect the real request instead of boilerplate instructions.
    public static func isCodexBoilerplatePrompt(_ text: String) -> Bool {
        text.hasPrefix("# AGENTS.md instructions for") || text.contains("<INSTRUCTIONS>")
    }

    static func parseCodexTranscript(
        fileURL: URL,
        surfaceTag: String = "CLI",
        ftsIndex: AgentHistoryFTSIndex? = nil
    ) -> AgentSessionRecord? {
        var dummy: [AgentHistoryFTSIndex.SessionIndexItem] = []
        let rec = parseCodexTranscript(fileURL: fileURL, surfaceTag: surfaceTag, ftsIndex: ftsIndex, toIndex: &dummy)
        if !dummy.isEmpty {
            ftsIndex?.indexSessionsBatch(dummy)
        }
        return rec
    }

    static func parseCodexTranscript(
        fileURL: URL,
        surfaceTag: String = "CLI",
        ftsIndex: AgentHistoryFTSIndex? = nil,
        toIndex: inout [AgentHistoryFTSIndex.SessionIndexItem]
    ) -> AgentSessionRecord? {
        let fileURL = URL(fileURLWithPath: fileURL.path)
        guard let lines = AgentHistoryJSONLSequence(url: fileURL, validateJSON: true) else { return nil }
        let dataSize = lines.fileSize

        var sessionID: String?
        var cwd: String?
        var turnCWD: String?
        var gitBranch: String?
        var firstPrompt: String?
        var turns: [AgentHistoryTurn] = []
        var messageCount = 0

        func extractText(_ content: Any?) -> String {
            if let str = content as? String { return str.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let items = content as? [[String: Any]] else { return "" }
            return items.compactMap { ($0["text"] ?? $0["input_text"]) as? String }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        #if !canImport(CryptoKit)
        guard let transcriptSpool = try? AgentHistoryTranscriptSpool() else { return nil }
        var hasTranscriptText = false
        func appendTranscript(_ text: String) throws {
            if hasTranscriptText { try transcriptSpool.append("\n") }
            try transcriptSpool.append(text)
            hasTranscriptText = true
        }
        var filesEdited: Set<String> = []
        var toolsCalled: Set<String> = []

        #else
        let filesEdited: Set<String> = []
        let toolsCalled: Set<String> = []
        #endif

        for line in lines {
            guard let json = historyJSONObject(line) else { continue }

            if sessionID == nil {
                sessionID = json["id"] as? String ?? json["session_id"] as? String
            }
            if let gitObj = json["git"] as? [String: Any] {
                if let b = gitObj["branch"] as? String { gitBranch = b }
            }

            let payload = json["payload"] as? [String: Any]

            let type = json["type"] as? String ?? ""
            if type == "session_meta" {
                if (payload?["source"] as? [String: Any])?["subagent"] != nil { return nil }
                if sessionID == nil { sessionID = payload?["session_id"] as? String ?? payload?["id"] as? String }
                if cwd == nil { cwd = payload?["cwd"] as? String }
                if gitBranch == nil { gitBranch = (payload?["git"] as? [String: Any])?["branch"] as? String }
                continue
            }
            if type == "turn_context" {
                if let path = payload?["cwd"] as? String, !path.isEmpty {
                    turnCWD = path
                    if cwd == nil { cwd = path }
                }
                continue
            }

            #if !canImport(CryptoKit)
            let itemType = (payload?["type"] as? String) ?? type
            if itemType == "function_call" {
                let name = (payload?["name"] as? String) ?? (json["name"] as? String) ?? ""
                if !name.isEmpty { toolsCalled.insert(name) }
                let args = (payload?["arguments"] as? String) ?? (json["arguments"] as? String)
                if let args, let argsData = args.data(using: .utf8),
                   let argsObj = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] {
                    for key in ["path", "file_path", "workdir"] {
                        if let p = argsObj[key] as? String, !p.isEmpty {
                            filesEdited.insert((p as NSString).lastPathComponent)
                        }
                    }
                }
            }

            #endif
            let isMessage = (type == "message") || (type == "response_item" && payload?["type"] as? String == "message")
            if isMessage {
                let role = ((payload?["role"] ?? json["role"]) as? String)?.lowercased() ?? ""
                if role == "user" || role == "assistant" {
                    let contentObj = payload?["content"] ?? json["content"]
                    let text = extractText(contentObj)
                    if !text.isEmpty {
                        if role == "user" && (isCodexBoilerplatePrompt(text) || text.hasPrefix("<environment_context>")) {
                            if cwd == nil, let startRange = text.range(of: "<cwd>"), let endRange = text.range(of: "</cwd>") {
                                cwd = String(text[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                            continue
                        }

                        #if !canImport(CryptoKit)
                        do { try appendTranscript(text) } catch { return nil }
                        #endif
                        messageCount += 1
                        if firstPrompt == nil && role == "user" {
                            firstPrompt = text
                        }

                        let turnRole = (role == "user") ? "YOU" : "AGENT"
                        if turns.count >= maxLatestTurns { turns.removeFirst() }
                        turns.append(AgentHistoryTurn(role: turnRole, content: String(text.prefix(turnContentLimit)),
                                                      projectPath: turnCWD ?? cwd ?? Self.home.path))
                    }
                }
            }
        }

        guard messageCount > 0 else { return nil }

        let finalCwd = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        let projectName = (finalCwd as NSString).lastPathComponent
        let resolvedID = sessionID ?? fileURL.deletingPathExtension().lastPathComponent
        let title = firstPrompt?.components(separatedBy: .newlines).first(where: { !$0.isEmpty })
            ?? "Codex Session \(resolvedID.prefix(8))"
        let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? dataSize

        let topicSegments = AgentSessionRecord.detectTopicSegments(title: title, firstPrompt: firstPrompt ?? "", turns: turns)
        let allFilesEdited = filesEdited.joined(separator: " ")

        #if canImport(CryptoKit)
        let fallbackSpool: AgentHistoryTranscriptSpool? = nil
        #else
        let fallbackSpool: AgentHistoryTranscriptSpool? = transcriptSpool
        #endif

        toIndex.append(
            AgentHistoryFTSIndex.SessionIndexItem(
                sessionID: resolvedID,
                transcriptPath: fileURL.path,
                mtime: modDate,
                fileSize: fileSize,
                title: title,
                firstPrompt: firstPrompt ?? "",
                latestTurnsText: turns.map(\.content).joined(separator: "\n"),
                fullTranscript: "",
                transcriptSpool: fallbackSpool,
                gitBranch: gitBranch,
                repoName: projectName,
                agentName: AgentKind.codex.displayName,
                surfaceTag: surfaceTag,
                topicSegments: topicSegments,
                filesEdited: allFilesEdited,
                toolsCalled: toolsCalled.joined(separator: " ")
            )
        )

        #if canImport(CryptoKit)
        toIndex[toIndex.count - 1].incrementalJSONL = true
        toIndex[toIndex.count - 1].transcriptModifiedAt = modDate
        toIndex[toIndex.count - 1].projectPath = finalCwd
        #endif

        let codexMeta = CodexTranscriptLine.meta(from: lines)
        guard lines.isValid else { toIndex.removeLast(); return nil }
        let resolvedModel = codexMeta.model
        let latestUsage = codexMeta.usage

        return AgentSessionRecord(
            id: resolvedID,
            agentKind: .codex,
            title: String(title.prefix(120)),
            projectPath: finalCwd,
            projectName: projectName.isEmpty ? "Home" : projectName,
            gitBranch: gitBranch,
            modelName: resolvedModel,
            messageCount: messageCount,
            updatedAt: modDate,
            firstPrompt: firstPrompt ?? "",
            latestTurns: turns,
            transcriptPath: fileURL.path,
            worktreeAvailable: FileManager.default.fileExists(atPath: finalCwd),
            surfaceTag: surfaceTag,
            topicSegments: topicSegments,
            usage: latestUsage
        )
    }

    #if canImport(SQLite3)
    /// Ids of Antigravity subagent conversations (`parent_conversation_id` set).
    static func antigravitySubagentIDs(dbPath: String) -> Set<String> {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT conversation_id FROM conversation_summaries WHERE parent_conversation_id != ''"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { ids.insert(String(cString: c)) }
        }
        return ids
    }
    #else
    static func antigravitySubagentIDs(dbPath: String) -> Set<String> { [] }
    #endif

    // MARK: - VS Code Copilot Chat Scanner

    public static func readVSCodeStorageSessions(
        storageDirs: [URL],
        ftsIndex: AgentHistoryFTSIndex? = nil
    ) -> [AgentSessionRecord] {
        var dummy: [String: FileCacheEntry] = [:]
        var empty: [String: FileStamp] = [:]
        return readVSCodeStorageSessions(storageDirs: storageDirs, ftsIndex: ftsIndex, fileCache: &dummy, nothingToRead: &empty)
    }

    /// Caps whole-file VS Code chat session loads to prevent memory spikes on oversized files.
    static let maxVSCodeSessionBytes = 32 * 1024 * 1024

    static func readVSCodeStorageSessions(
        storageDirs: [URL],
        ftsIndex: AgentHistoryFTSIndex? = nil,
        fileCache: inout [String: FileCacheEntry],
        nothingToRead: inout [String: FileStamp],
        maxSessionBytes: Int = maxVSCodeSessionBytes
    ) -> [AgentSessionRecord] {
        let fm = FileManager.default
        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var indexed: Set<String> = []

        for storageDir in storageDirs {
            guard let workspaces = try? fm.contentsOfDirectory(atPath: storageDir.path) else { continue }
            let surfaceTag = storageDir.path.contains("Code - Insiders") ? "Insiders" : "VS Code"

            for workspace in workspaces {
                let dir = storageDir.appendingPathComponent(workspace)
                guard let files = try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("chatSessions").path),
                      !files.isEmpty else { continue }
                let projectPath = vscodeWorkspacePath(dir.appendingPathComponent("workspace.json"))
                for file in files where file.hasSuffix(".json") || file.hasSuffix(".jsonl") {
                    let url = dir.appendingPathComponent("chatSessions").appendingPathComponent(file)
                    guard let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                          let mtime = rv.contentModificationDate, let size = rv.fileSize,
                          size <= maxSessionBytes else { continue }
                    let path = url.path
                    let stamp = FileStamp(mtime: mtime, size: size)
                    if nothingToRead[path] == stamp { continue }

                    if let cached = fileCache[path],
                       cached.mtime == mtime && cached.size == size {
                        if let ftsIndex = ftsIndex {
                            // The index holds the time of the last message, as `vscodeRecord` gives it.
                            // Another workspace can hold a copy of the chat; the index has room for one.
                            if indexed.contains(cached.record.id)
                                || !ftsIndex.needsReindex(sessionID: cached.record.id, mtime: cached.record.updatedAt, fileSize: size) {
                                indexed.insert(cached.record.id)
                                records.append(cached.record)
                                continue
                            }
                        } else {
                            records.append(cached.record)
                            continue
                        }
                    }

                    guard let record = autoreleasepool(invoking: { () -> AgentSessionRecord? in
                        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                        guard let session = VSCodeChatSession.parse(data, isJSONL: file.hasSuffix(".jsonl")),
                              !session.requests.isEmpty else {
                            nothingToRead[path] = stamp
                            return nil
                        }
                        return vscodeRecord(session, projectPath: projectPath, transcriptPath: url.path, fallbackDate: mtime, fileSize: size, ftsIndex: ftsIndex, surfaceTag: surfaceTag)
                    })
                    else { continue }
                    fileCache[path] = FileCacheEntry(mtime: mtime, size: size, record: record)
                    indexed.insert(record.id)
                    records.append(record)
                    toSave.append(CachedSessionEntry(record: record, mtime: mtime, fileSize: size))
                }
            }
        }
        if !toSave.isEmpty {
            ftsIndex?.saveRecordsBatch(toSave)
        }
        return records
    }

    /// Copilot Chat sessions from VS Code's workspace storage — see `VSCodeChatSession`.
    public func scanVSCodeCopilotChat() async -> [AgentSessionRecord] {
        let dirs = Self.vscodeStores.filter { FileManager.default.fileExists(atPath: $0.path) }

        return Self.readVSCodeStorageSessions(storageDirs: dirs, ftsIndex: ftsIndex, fileCache: &fileCache, nothingToRead: &nothingToRead)
    }

    /// `workspace.json` holds `folder` (a `file://` dir) or `workspace` (a `.code-workspace`
    /// file — its directory is used). Falls back to home when neither resolves.
    static func vscodeWorkspacePath(_ workspaceJSON: URL) -> String {
        let json = (try? Data(contentsOf: workspaceJSON))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        if let folder = json["folder"].flatMap(URL.init(string:)), folder.isFileURL { return folder.path }
        if let file = json["workspace"].flatMap(URL.init(string:)), file.isFileURL {
            return file.deletingLastPathComponent().path
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    static func vscodeRecord(
        _ session: VSCodeChatSession,
        projectPath: String,
        transcriptPath: String,
        fallbackDate: Date,
        fileSize: Int = 0,
        ftsIndex: AgentHistoryFTSIndex? = nil,
        surfaceTag: String? = nil
    ) -> AgentSessionRecord? {
        guard let first = session.requests.first else { return nil }
        var turns: [AgentHistoryTurn] = []
        var fullTranscriptParts: [String] = []

        for request in session.requests {
            fullTranscriptParts.append(request.prompt)
            turns.append(AgentHistoryTurn(role: "YOU", content: String(request.prompt.prefix(turnContentLimit))))
            if !request.response.isEmpty {
                fullTranscriptParts.append(request.response)
                turns.append(AgentHistoryTurn(role: "AGENT", content: String(request.response.prefix(turnContentLimit))))
            }
        }
        let title = session.title
            ?? first.prompt.components(separatedBy: .newlines).first(where: { !$0.isEmpty })
            ?? "VS Code Chat \(session.sessionID.prefix(8))"
        let modDate = session.lastMessageDate ?? fallbackDate
        let repoName = URL(fileURLWithPath: projectPath).lastPathComponent

        ftsIndex?.indexSession(
            sessionID: session.sessionID,
            title: title,
            firstPrompt: first.prompt,
            fullTranscript: fullTranscriptParts.joined(separator: "\n"),
            gitBranch: nil,
            repoName: repoName,
            agentName: AgentKind.copilot.displayName,
            filesEdited: "",
            toolsCalled: "",
            transcriptPath: transcriptPath,
            mtime: modDate,
            fileSize: fileSize,
            surfaceTag: surfaceTag
        )

        return AgentSessionRecord(
            id: session.sessionID,
            agentKind: .copilot,
            title: String(title.prefix(120)),
            projectPath: projectPath,
            projectName: repoName,
            messageCount: turns.count,
            updatedAt: modDate,
            firstPrompt: first.prompt,
            latestTurns: Array(turns.suffix(maxLatestTurns)),
            transcriptPath: transcriptPath,
            worktreeAvailable: false,
            placement: .vscode,
            surfaceTag: surfaceTag
        )
    }

    // MARK: - Copilot Scanner

    #if canImport(SQLite3)
    /// GitHub Copilot CLI keeps its own conversation history in a SQLite db
    /// (`~/.copilot/session-store.db`, `sessions` + `turns` tables) — not JSONL like the other
    /// three agents. Root path is shared by the CLI and any desktop wrapper on this machine
    /// (no separate desktop transcript store was found), so no CLI/desktop split is needed here.
    public func scanCopilot() async -> [AgentSessionRecord] {
        scanCopilot(dbURL: Self.copilotStore.appendingPathComponent("session-store.db"))
    }

    func scanCopilot(dbURL: URL) -> [AgentSessionRecord] {
        let stamp = CopilotStoreStamp(dbURL)
        guard stamp.modifiedAt != nil else {
            copilotCache = nil
            return []
        }
        if let cached = copilotCache, cached.stamp == stamp {
            return cached.records
        }

        guard let records = Self.loadCopilotSessions(dbPath: dbURL.path, ftsIndex: ftsIndex) else {
            return copilotCache?.records ?? ftsIndex.loadCachedEntries()
                .map(\.record)
                .filter { $0.agentKind == .copilot && $0.transcriptPath == dbURL.path }
        }
        copilotCache = (stamp: stamp, records: records)
        return records
    }

    public static func readCopilotSessions(dbPath: String, ftsIndex: AgentHistoryFTSIndex? = nil) -> [AgentSessionRecord] {
        loadCopilotSessions(dbPath: dbPath, ftsIndex: ftsIndex) ?? []
    }

    /// An unreadable vendor store is distinct from a successful read of an empty store.
    private static func loadCopilotSessions(dbPath: String, ftsIndex: AgentHistoryFTSIndex?) -> [AgentSessionRecord]? {
        guard let db = AgentStoreReader.open(dbPath) else { return nil }
        defer { sqlite3_close(db) }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackIso = ISO8601DateFormatter()
        func parseDate(_ s: String?) -> Date? {
            guard let s, !s.isEmpty else { return nil }
            return isoFormatter.date(from: s) ?? fallbackIso.date(from: s)
        }

        var records: [AgentSessionRecord] = []
        var toSave: [CachedSessionEntry] = []
        var sessionStmt: OpaquePointer?
        var hasHostType = true
        let sessionSQL = "SELECT id, cwd, repository, branch, summary, updated_at, host_type FROM sessions ORDER BY updated_at DESC"
        if sqlite3_prepare_v2(db, sessionSQL, -1, &sessionStmt, nil) != SQLITE_OK {
            hasHostType = false
            let fallbackSQL = "SELECT id, cwd, repository, branch, summary, updated_at FROM sessions ORDER BY updated_at DESC"
            guard sqlite3_prepare_v2(db, fallbackSQL, -1, &sessionStmt, nil) == SQLITE_OK else { return nil }
        }
        defer { sqlite3_finalize(sessionStmt) }

        var status = sqlite3_step(sessionStmt)
        while status == SQLITE_ROW {
            defer { status = sqlite3_step(sessionStmt) }
            guard let idCStr = sqlite3_column_text(sessionStmt, 0) else { continue }
            let id = String(cString: idCStr)
            let cwd = sqlite3_column_text(sessionStmt, 1).map { String(cString: $0) }
            let repository = sqlite3_column_text(sessionStmt, 2).map { String(cString: $0) }
            let branch = sqlite3_column_text(sessionStmt, 3).map { String(cString: $0) }
            let summary = sqlite3_column_text(sessionStmt, 4).map { String(cString: $0) }
            let updatedAtStr = sqlite3_column_text(sessionStmt, 5).map { String(cString: $0) }
            let hostTypeStr: String?
            if hasHostType {
                hostTypeStr = sqlite3_column_text(sessionStmt, 6).map { String(cString: $0) }
            } else {
                hostTypeStr = nil
            }

            let surfaceTag: String
            if let host = hostTypeStr?.lowercased() {
                if host == "ado" {
                    surfaceTag = "ADO"
                } else if host == "github" {
                    surfaceTag = "GitHub"
                } else {
                    surfaceTag = "CLI"
                }
            } else {
                surfaceTag = "CLI"
            }

            let (firstPrompt, turns, fullTranscript, messageCount) = readCopilotTurns(db: db, sessionID: id)
            guard messageCount > 0 || !(summary ?? "").isEmpty else { continue }

            let finalPath = (cwd?.isEmpty == false ? cwd : repository) ?? home.path
            let projectName = (finalPath as NSString).lastPathComponent
            let title = (summary?.isEmpty == false ? summary : nil)
                ?? firstPrompt?.components(separatedBy: .newlines).first(where: { !$0.isEmpty })
                ?? "Copilot Session \(id.prefix(8))"
            let modDate = parseDate(updatedAtStr) ?? Date()
            let transcriptSize = fullTranscript.utf8.count

            ftsIndex?.indexSession(
                sessionID: id,
                title: title,
                firstPrompt: firstPrompt ?? "",
                fullTranscript: fullTranscript,
                gitBranch: branch,
                repoName: projectName,
                agentName: AgentKind.copilot.displayName,
                filesEdited: "",
                toolsCalled: "",
                transcriptPath: dbPath,
                mtime: modDate,
                fileSize: transcriptSize,
                surfaceTag: surfaceTag
            )

            let record = AgentSessionRecord(
                id: id,
                agentKind: .copilot,
                title: String(title.prefix(120)),
                projectPath: finalPath,
                projectName: projectName.isEmpty ? "Home" : projectName,
                gitBranch: (branch?.isEmpty == false) ? branch : nil,
                modelName: nil,
                messageCount: messageCount,
                updatedAt: modDate,
                firstPrompt: firstPrompt ?? "",
                latestTurns: turns,
                transcriptPath: dbPath,
                worktreeAvailable: FileManager.default.fileExists(atPath: finalPath),
                surfaceTag: surfaceTag
            )
            toSave.append(CachedSessionEntry(record: record, mtime: modDate, fileSize: transcriptSize))
            records.append(record)
        }
        guard status == SQLITE_DONE else { return nil }
        if !toSave.isEmpty {
            ftsIndex?.saveRecordsBatch(toSave)
        }
        return records
    }

    /// Returns (firstPrompt, latestTurns, fullTranscript, messageCount) for one session's `turns` rows.
    private static func readCopilotTurns(db: OpaquePointer, sessionID: String) -> (String?, [AgentHistoryTurn], String, Int) {
        var stmt: OpaquePointer?
        let sql = "SELECT user_message, assistant_response FROM turns WHERE session_id = ? ORDER BY turn_index ASC"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return (nil, [], "", 0) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))

        var firstPrompt: String?
        var allTurns: [AgentHistoryTurn] = []
        var fullTranscriptParts: [String] = []
        var messageCount = 0

        while sqlite3_step(stmt) == SQLITE_ROW {
            let userMsg = sqlite3_column_text(stmt, 0).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            let assistantMsg = sqlite3_column_text(stmt, 1).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let userMsg, !userMsg.isEmpty {
                if firstPrompt == nil { firstPrompt = userMsg }
                fullTranscriptParts.append(userMsg)
                allTurns.append(AgentHistoryTurn(role: "YOU", content: String(userMsg.prefix(turnContentLimit))))
                messageCount += 1
            }
            if let assistantMsg, !assistantMsg.isEmpty {
                fullTranscriptParts.append(assistantMsg)
                allTurns.append(AgentHistoryTurn(role: "AGENT", content: String(assistantMsg.prefix(turnContentLimit))))
                messageCount += 1
            }
        }
        let latest = Array(allTurns.suffix(maxLatestTurns))
        return (firstPrompt, latest, fullTranscriptParts.joined(separator: "\n"), messageCount)
    }
    #else
    public func scanCopilot() async -> [AgentSessionRecord] { [] }
    #endif
}
