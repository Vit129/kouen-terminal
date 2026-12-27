import Foundation

/// A Claude session started on mobile, claude.ai/code or Claude Desktop, with its transcript on this Mac.
public struct ExternalClaudeSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let origin: ClaudeSessionOrigin
    public let title: String
    public let projectPath: String
    public let updatedAt: Date

    public init(id: String, origin: ClaudeSessionOrigin, title: String, projectPath: String, updatedAt: Date) {
        self.id = id
        self.origin = origin
        self.title = title
        self.projectPath = projectPath
        self.updatedAt = updatedAt
    }

    public var projectName: String { (projectPath as NSString).lastPathComponent }
}

/// What the row's button does.
public enum ExternalSessionOpenPlan: Equatable, Sendable {
    public enum LiveState: Equatable, Sendable { case ended, elsewhere, inKouen, unknown }

    case resume
    /// The original may still be open elsewhere. Two processes on one session write to the same
    /// transcript and lose messages, so continue in a fork.
    case copy
    case unavailable
    case alreadyInKouen

    /// A transcript written this recently is treated as still open even with no live process listed.
    static let recentWrite: TimeInterval = 120

    static func liveState(
        of session: ExternalClaudeSession, registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>, now: Date
    ) -> LiveState {
        let owners = registry.entries.filter { $0.sessionID == session.id }
        if owners.contains(where: { $0.isTerminal(in: kouenPIDs) }) { return .inKouen }
        if !owners.isEmpty { return .elsewhere }
        if !registry.isReliable || now.timeIntervalSince(session.updatedAt) < recentWrite { return .unknown }
        return .ended
    }

    public static func current(
        for session: ExternalClaudeSession, registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>, now: Date = Date()
    ) -> ExternalSessionOpenPlan {
        make(live: liveState(of: session, registry: registry, kouenPIDs: kouenPIDs, now: now),
             folderExists: folderExists(session.projectPath))
    }

    static func folderExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func make(live: LiveState, folderExists: Bool) -> ExternalSessionOpenPlan {
        switch live {
        case .inKouen: return .alreadyInKouen
        case _ where !folderExists: return .unavailable
        case .ended: return .resume
        case .elsewhere, .unknown: return .copy
        }
    }

    /// The command for a new pane; `copyID` is the id a copy will get. nil when there is nothing to run.
    public func command(sessionID: String, copyID: String, mode: AgentSessionMode) -> String? {
        let resume = AgentLaunchCommands.resume(kind: .claudeCode, sessionID: sessionID, mode: mode)
        switch self {
        case .resume: return resume
        case .copy: return "\(resume) --fork-session --session-id \(copyID)"
        case .unavailable, .alreadyInKouen: return nil
        }
    }
}

public struct ExternalSessionRow: Identifiable, Equatable, Sendable {
    public let session: ExternalClaudeSession
    public let plan: ExternalSessionOpenPlan
    public let live: ExternalSessionOpenPlan.LiveState
    public var id: String { session.id }

    public init(session: ExternalClaudeSession, plan: ExternalSessionOpenPlan, live: ExternalSessionOpenPlan.LiveState) {
        self.session = session
        self.plan = plan
        self.live = live
    }
}

public enum ExternalSessionList {
    static let window: TimeInterval = 24 * 60 * 60
    static let maxRows = 5

    /// Rows for "From mobile & Desktop": last 24 hours, newest first, not opened in Kouen yet.
    static func rows(
        sessions: [ExternalClaudeSession], opened: Set<String>, registry: ClaudeLiveSessionRegistry,
        kouenPIDs: Set<Int32>, now: Date, folderExists: (String) -> Bool
    ) -> [ExternalSessionRow] {
        let rows = sessions
            .filter { $0.origin.isExternal && !opened.contains($0.id) && now.timeIntervalSince($0.updatedAt) <= window }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { session -> ExternalSessionRow in
                let live = ExternalSessionOpenPlan.liveState(of: session, registry: registry, kouenPIDs: kouenPIDs, now: now)
                return ExternalSessionRow(
                    session: session, plan: .make(live: live, folderExists: folderExists(session.projectPath)), live: live)
            }
            .filter { $0.plan != .alreadyInKouen }
        return Array(rows.prefix(maxRows))
    }
}
