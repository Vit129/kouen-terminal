import Foundation
import KouenIPC

/// Names a session by the first thing the user asked its agent.
public enum AgentTaskTitle {
    /// One readable line from a raw first prompt, or nil when nothing human is left.
    public static func clean(_ rawPrompt: String, maxLength: Int = 60) -> String? {
        nil
    }

    /// Reads the agent's local transcript. Does file I/O: never call it on the main thread.
    public static func load(
        kind: AgentKind,
        sessionID: String,
        cwd: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        nil
    }
}
