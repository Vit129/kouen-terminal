import AppKit
import Foundation
import KouenCore
import KouenIPC
import UniformTypeIdentifiers

/// Generic external-app handoff service: copies `cd '<cwd>' && <resumeCommand>` to the pasteboard
/// and launches/focuses any target macOS app specified by `appName` (or chosen by the user).
@MainActor
enum ExternalAppHandoffService {
    /// Resolves a live `Tab` (and optional pane `surfaceID`) to its working directory and latest
    /// matching agent resume command (if available), then prompts the user to pick an app.
    static func handoffTab(_ tab: Tab, surfaceID: UUID? = nil) {
        let cwd = (tab.worktreePath?.isEmpty == false ? tab.worktreePath : nil) ?? tab.cwd
        let agentKind = surfaceID.flatMap { tab.paneAgents?[$0.uuidString]?.kind } ?? tab.agent?.kind
        handoffDirectory(cwd: cwd, fallbackCwd: tab.cwd, agentKind: agentKind)
    }

    /// Resolves a workspace/session directory and optional agent kind to its latest matching
    /// resume command (if available), then prompts the user to pick an app.
    static func handoffDirectory(cwd: String, fallbackCwd: String? = nil, agentKind: AgentKind? = nil) {
        Task { @MainActor in
            let records = await AgentHistoryScanner.shared.getOrScan(force: false)
            let matched = records.first { rec in
                let samePath = rec.projectPath == cwd || (fallbackCwd != nil && rec.projectPath == fallbackCwd)
                if let agentKind {
                    return samePath && rec.agentKind == agentKind
                }
                return samePath
            }
            let resumeCmd: String? = matched.map { rec in
                let mode = KouenSettings.load().sessionMode(for: rec.agentKind)
                return rec.effectiveResumeCommand(mode: mode)
            }
            chooseAndHandoff(cwd: cwd, resumeCommand: resumeCmd)
        }
    }

    /// Prompts the user to pick any `.app` bundle (non-blocking after menu dismissal) and hands off the session to it.
    static func chooseAndHandoff(cwd: String?, resumeCommand: String?) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = "Open Session in External App"
            panel.prompt = "Open"
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
            panel.begin { response in
                guard response == .OK, let appURL = panel.url else { return }
                handoff(appName: appURL.path, cwd: cwd, resumeCommand: resumeCommand)
            }
        }
    }

    /// Hands off a workspace and optional resume command to any macOS app by `appName` or `.app` path.
    @discardableResult
    static func handoff(appName: String, cwd: String?, resumeCommand: String?) -> Bool {
        if let command = ExternalAppHandoff.buildShellCommand(cwd: cwd, resumeCommand: resumeCommand) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
        guard let args = ExternalAppHandoff.buildOpenArguments(appName: appName, cwd: cwd) else {
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}
