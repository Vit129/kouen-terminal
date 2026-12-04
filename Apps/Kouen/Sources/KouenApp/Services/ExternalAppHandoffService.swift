import AppKit
import Foundation
import KouenCore

/// Generic external-app handoff service: copies `cd '<cwd>' && <resumeCommand>` to the pasteboard
/// and launches/focuses any target macOS app specified by `appName`.
@MainActor
enum ExternalAppHandoffService {
    static func installedAppNames() -> [String] {
        ExternalAppHandoff.discoverInstalledApps()
    }

    /// Hands off a workspace and optional resume command to any macOS app by `appName`.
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
