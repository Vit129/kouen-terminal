import Foundation
import KouenIPC

/// Pure decision logic for whether an automation run starts fresh (optionally pinning a UUID),
/// resumes an existing session, or falls back to fresh with a reason.
public enum AutomationSessionPlan: Equatable, Sendable {
    case fresh(pinnedID: String?)
    case resume(id: String)
    case freshFallback(reason: String, pinnedID: String?)

    public static func decide(
        mode: String,
        kind: AgentKind,
        lastSessionID: String?,
        transcriptExists: (String) -> Bool,
        newID: () -> String = { UUID().uuidString.lowercased() }
    ) -> AutomationSessionPlan {
        let canPin = AgentLaunchCommands.supportsSessionPinning(kind: kind)
        guard mode == "reuse", AgentLaunchCommands.supportsSessionReuse(kind: kind) else {
            return .fresh(pinnedID: canPin ? newID() : nil)
        }
        guard let lastSessionID, let uuid = UUID(uuidString: lastSessionID) else {
            return .freshFallback(reason: "no previous session", pinnedID: canPin ? newID() : nil)
        }
        let normalized = uuid.uuidString.lowercased()
        if transcriptExists(normalized) {
            return .resume(id: normalized)
        }
        return .freshFallback(reason: "previous session not found", pinnedID: canPin ? newID() : nil)
    }

    /// Checks `<projectsDir>/*/<sessionID>.jsonl` directly via `FileManager`.
    /// shortcut: runs under the registry lock on fire; avoids `AgentHistoryScanner` full-disk/FTS scan,
    /// capped at 500 project directories to stay sub-millisecond.
    public static func claudeTranscriptExists(
        sessionID: String,
        projectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
    ) -> Bool {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        let fileName = "\(sessionID).jsonl"
        for folder in folders.prefix(500) {
            let candidate = folder.appendingPathComponent(fileName)
            if fm.fileExists(atPath: candidate.path) {
                return true
            }
        }
        return false
    }
}
