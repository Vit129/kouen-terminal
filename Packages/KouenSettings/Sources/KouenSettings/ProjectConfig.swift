import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Per-repository configuration read from `kouen.json` at the repo root.
/// Teams commit this file to share project setup (agent auto-start, run scripts, etc.).
public struct ProjectConfig: Codable, Sendable, Equatable {
    /// Command to run once when a new session is created at this repo.
    public var setupScript: String?
    /// Repeatable command launched by ⌘R in a dedicated RUN surface.
    public var runScript: String?
    /// Command to run before archiving/closing a session.
    public var archiveScript: String?
    /// Workspace name to auto-assign sessions created at this repo.
    public var workspace: String?
    /// Environment variables injected into the session's shell.
    public var env: [String: String]?
    /// Agent identifier hint for status tracking (e.g. "claude-code", "codex").
    public var agent: String?
    /// Default base ref for worktree creation (e.g. "origin/main").
    public var baseRef: String?
    /// When true, agent-detected sessions auto-get their own worktree for branch isolation.
    public var isolateAgents: Bool?

    public init(
        setupScript: String? = nil,
        runScript: String? = nil,
        archiveScript: String? = nil,
        workspace: String? = nil,
        env: [String: String]? = nil,
        agent: String? = nil,
        baseRef: String? = nil,
        isolateAgents: Bool? = nil
    ) {
        self.setupScript = setupScript
        self.runScript = runScript
        self.archiveScript = archiveScript
        self.workspace = workspace
        self.env = env
        self.agent = agent
        self.baseRef = baseRef
        self.isolateAgents = isolateAgents
    }

    /// Reads `kouen.json` from the given directory, returning nil if not found or unparseable.
    /// Personal override: `~/.config/kouen/projects/<repo-folder-name>.json` takes precedence.
    public static func load(from directory: String) -> ProjectConfig? {
        // Check personal override first
        let repoName = (directory as NSString).lastPathComponent
        let overridePath = NSHomeDirectory() + "/.config/kouen/projects/\(repoName).json"
        if FileManager.default.fileExists(atPath: overridePath),
           let data = FileManager.default.contents(atPath: overridePath),
           let config = try? JSONDecoder().decode(ProjectConfig.self, from: data) {
            return config
        }
        // Fall back to repo-local kouen.json
        let path = (directory as NSString).appendingPathComponent("kouen.json")
        guard FileManager.default.fileExists(atPath: path),
              let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return try? JSONDecoder().decode(ProjectConfig.self, from: data)
    }

    private static let activeProcessesLock = NSLock()
    private nonisolated(unsafe) static var activeProcesses: [ObjectIdentifier: Process] = [:]

    /// Number of currently tracked setup script processes.
    public static var activeSetupProcessCount: Int {
        activeProcessesLock.lock()
        defer { activeProcessesLock.unlock() }
        return activeProcesses.count
    }

    /// Starts the repo's `setupScript` in a freshly created worktree without waiting for it.
    /// Config is read from the PARENT repo — the worktree's own folder name is the task slug, so
    /// `load(from:)` would look up `~/.config/kouen/projects/<slug>.json` and miss the personal
    /// override. Detached because callers sit on a synchronous daemon/IPC handler where an
    /// `npm install` would stall every other client; output goes to a temp log for diagnosis.
    /// Returns false when there is no script or it fails to spawn.
    @discardableResult
    public static func launchSetupScript(
        parentRepoPath: String,
        worktreePath: String,
        isTrusted: Bool = false
    ) -> Bool {
        launchSetupScriptProcess(
            parentRepoPath: parentRepoPath,
            worktreePath: worktreePath,
            isTrusted: isTrusted
        ) != nil
    }

    /// Starts the repo's `setupScript` and returns its `Process` handle while tracking it for
    /// shutdown termination and awaiting. Fail-closed: returns nil unless `isTrusted` is true.
    @discardableResult
    public static func launchSetupScriptProcess(
        parentRepoPath: String,
        worktreePath: String,
        isTrusted: Bool = false
    ) -> Process? {
        guard isTrusted else { return nil }
        guard let script = load(from: parentRepoPath)?.setupScript, !script.isEmpty else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = URL(fileURLWithPath: worktreePath)
        var environment = ProcessInfo.processInfo.environment
        environment["KOUEN_PARENT_REPO"] = parentRepoPath
        environment["KOUEN_WORKTREE_PATH"] = worktreePath
        process.environment = environment
        let logPath = NSTemporaryDirectory() + "kouen-setup-\((worktreePath as NSString).lastPathComponent).log"
        _ = FileManager.default.createFile(atPath: logPath, contents: nil)
        let log = FileHandle(forWritingAtPath: logPath)
        defer { try? log?.close() }
        process.standardOutput = log ?? FileHandle.nullDevice
        process.standardError = log ?? FileHandle.nullDevice

        let key = ObjectIdentifier(process)
        process.terminationHandler = { _ in
            activeProcessesLock.lock()
            activeProcesses.removeValue(forKey: key)
            activeProcessesLock.unlock()
        }
        activeProcessesLock.lock()
        activeProcesses[key] = process
        activeProcessesLock.unlock()

        do {
            try process.run()
            return process
        } catch {
            activeProcessesLock.lock()
            activeProcesses.removeValue(forKey: key)
            activeProcessesLock.unlock()
            return nil
        }
    }

    /// Waits up to `timeout` seconds for all tracked setup script processes to exit.
    @discardableResult
    public static func waitForAllSetupScripts(timeout: TimeInterval = 5.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            activeProcessesLock.lock()
            let running = activeProcesses.values.filter { $0.isRunning }
            activeProcessesLock.unlock()
            if running.isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        activeProcessesLock.lock()
        let remaining = activeProcesses.values.filter { $0.isRunning }
        activeProcessesLock.unlock()
        return remaining.isEmpty
    }

    /// Terminates all tracked setup script processes (SIGTERM, escalating to SIGKILL after `killGrace`).
    public static func terminateAllSetupScripts(killGrace: TimeInterval = 1.0) {
        activeProcessesLock.lock()
        let processes = Array(activeProcesses.values)
        activeProcessesLock.unlock()

        for process in processes where process.isRunning {
            process.terminate()
        }

        let graceDeadline = Date().addingTimeInterval(killGrace)
        while Date() < graceDeadline {
            if processes.allSatisfy({ !$0.isRunning }) { break }
            Thread.sleep(forTimeInterval: 0.02)
        }

        for process in processes where process.isRunning {
            let pid = process.processIdentifier
            if pid > 1 {
                _ = kill(pid, SIGKILL)
            }
            process.waitUntilExit()
        }

        activeProcessesLock.lock()
        for process in processes where !process.isRunning {
            activeProcesses.removeValue(forKey: ObjectIdentifier(process))
        }
        activeProcessesLock.unlock()
    }
}
