import AppKit
import KouenCore

/// What can be done with a past session, shared by the History view and the search window.
@MainActor
enum AgentSessionCommands {
    /// shortcut: checked once per launch (menus are built for every row); install or remove a CLI
    /// and it shows up after a relaunch. Upgrade to a refresh-on-open if that bites.
    private static let installedAgentKinds: Set<AgentKind> = Set(
        AgentLaunchCommands.configs.keys.filter { AgentAvailabilityChecker.isInstalled($0) }
    )

    static func isLive(_ record: AgentSessionRecord) -> Bool {
        record.liveStatus != nil || record.placement != .local
    }

    static func canResume(_ record: AgentSessionRecord) -> Bool {
        guard record.worktreeAvailable else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: record.projectPath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func handoffTargets(from kind: AgentKind) -> [AgentKind] {
        installedAgentKinds.filter { $0 != .cursor && $0 != kind }.sorted { $0.displayName < $1.displayName }
    }

    static func copyResumeCommand(_ record: AgentSessionRecord, turnIndex: Int? = nil) {
        var command = record.effectiveResumeCommand(mode: KouenSettings.load().sessionMode(for: record.agentKind))
        if let turnIndex { command += " # turn \(turnIndex + 1)" }
        copyCommand(command, cwd: record.projectPath)
    }

    static func copyResumeCommand(_ session: ExternalClaudeSession) {
        let mode = KouenSettings.load().sessionMode(for: .claudeCode)
        copyCommand(AgentLaunchCommands.resume(kind: .claudeCode, sessionID: session.id, mode: mode), cwd: session.projectPath)
    }

    /// The line enters the project first, so it resumes in the right directory wherever it is pasted.
    private static func copyCommand(_ command: String, cwd: String) {
        copy(ExternalAppHandoff.buildShellCommand(cwd: cwd, resumeCommand: command) ?? command)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
