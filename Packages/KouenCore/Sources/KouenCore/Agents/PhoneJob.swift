import Foundation
import KouenIPC

/// Work sent from the phone that runs on this Mac without a terminal of its own: under a `claude rc` pane, or
/// in the background service of `agy remote-control`.
public struct PhoneJob: Identifiable, Equatable, Sendable {
    /// The session or conversation ID of its agent.
    public let id: String
    public let agent: AgentKind
    /// The `claude rc` process that runs the job, which is what a Kouen pane knows. nil for agy, whose service has no pane.
    public let hostPID: Int32?
    public let title: String
    public let projectPath: String
    public let isWorking: Bool
    public let updatedAt: Date?

    public init(id: String, agent: AgentKind, hostPID: Int32?, title: String, projectPath: String, isWorking: Bool, updatedAt: Date?) {
        self.id = id
        self.agent = agent
        self.hostPID = hostPID
        self.title = title
        self.projectPath = projectPath
        self.isWorking = isWorking
        self.updatedAt = updatedAt
    }
}

public enum PhoneJobList {
    /// Reads the live registry, process parents and first prompts. Does file I/O: never call it on the main thread.
    public static func read(
        directory: URL = ClaudeLiveSessionRegistry.defaultDirectory, kouenPIDs: Set<Int32>
    ) -> [PhoneJob] {
        jobs(
            registry: .read(directory: directory), kouenPIDs: kouenPIDs,
            parentPID: AgentProcessProbe.parentPID(of:),
            firstPrompt: { AgentTaskTitle.load(kind: .claudeCode, sessionID: $0.sessionID, cwd: $0.cwd) })
    }

    /// Newest first. A session nobody has written to yet has no prompt: `claude rc` keeps one ready, and it is not a job.
    static func jobs(
        registry: ClaudeLiveSessionRegistry, kouenPIDs: Set<Int32>,
        parentPID: (Int32) -> Int32?, firstPrompt: (ClaudeLiveSessionRegistry.Entry) -> String?
    ) -> [PhoneJob] {
        let found = registry.entries.compactMap { entry -> (entry: ClaudeLiveSessionRegistry.Entry, host: Int32, prompt: String, cwd: String)? in
            // The ID ends up in a shell command, so it must be a real UUID.
            guard entry.entrypoint != "cli", UUID(uuidString: entry.sessionID) != nil, let cwd = entry.cwd,
                  let host = parentPID(entry.pid), kouenPIDs.contains(host),
                  let prompt = firstPrompt(entry) else { return nil }
            return (entry, host, prompt, cwd)
        }
        let names = Dictionary(grouping: found.compactMap(\.entry.userName), by: { $0 })
        return found.map { job in
            // A name says something only when no other job has it and it is not just the folder.
            let name = job.entry.userName.flatMap { name in
                names[name]?.count == 1 && name != (job.cwd as NSString).lastPathComponent ? name : nil
            }
            return PhoneJob(
                id: job.entry.sessionID, agent: .claudeCode, hostPID: job.host, title: name ?? job.prompt, projectPath: job.cwd,
                isWorking: job.entry.status == "busy", updatedAt: job.entry.updatedAt ?? job.entry.startedAt)
        }
        .sorted { ($0.updatedAt ?? .distantPast, $0.id) > ($1.updatedAt ?? .distantPast, $1.id) }
    }
}
