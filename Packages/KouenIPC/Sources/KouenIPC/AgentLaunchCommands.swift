import Foundation

/// Launch and resume configuration for an agent family.
public struct AgentLaunchConfig: Sendable {
    public enum ResumeStyle: Sendable, Equatable {
        /// Subcommand style: e.g. `codex resume <sessionID>`
        case subcommand(String)
        /// Flag style: e.g. `claude --resume <sessionID>` or `agy --conversation <sessionID>`
        case flag(String)
        /// Bare session ID: e.g. `binary <sessionID>`
        case bare
        /// Agent does not support CLI resume via session ID
        case none
    }

    public let binary: String
    public let supportedModes: Set<AgentSessionMode>
    public let cloudFallback: AgentSessionMode
    public let launchFlags: [AgentSessionMode: [String]]
    public let resumeStyle: ResumeStyle
    public let appendModeFlagsOnResume: Bool
    public let modelFlag: String?
    public let effortFlag: String?
    public let effortValuePrefix: String
    public let sessionIDFlag: String?

    public init(
        binary: String,
        supportedModes: Set<AgentSessionMode> = [.local],
        cloudFallback: AgentSessionMode = .local,
        launchFlags: [AgentSessionMode: [String]] = [:],
        resumeStyle: ResumeStyle = .flag("--resume"),
        appendModeFlagsOnResume: Bool = false,
        modelFlag: String? = nil,
        effortFlag: String? = nil,
        effortValuePrefix: String = "",
        sessionIDFlag: String? = nil
    ) {
        self.binary = binary
        self.supportedModes = supportedModes
        self.cloudFallback = cloudFallback
        self.launchFlags = launchFlags
        self.resumeStyle = resumeStyle
        self.appendModeFlagsOnResume = appendModeFlagsOnResume
        self.modelFlag = modelFlag
        self.effortFlag = effortFlag
        self.effortValuePrefix = effortValuePrefix
        self.sessionIDFlag = sessionIDFlag
    }
}

/// Centralized launch and resume command builder for CLI agents across session modes.
public enum AgentLaunchCommands {
    /// Remote control prefix for vendors that support session name prefixes (e.g. Claude Code).
    public static let remoteControlNamePrefix = "kouen"

    /// Declarative launch and resume configs per agent kind.
    public static let configs: [AgentKind: AgentLaunchConfig] = [
        .claudeCode: AgentLaunchConfig(
            binary: "claude",
            supportedModes: [.local, .remoteControl, .cloud],
            cloudFallback: .remoteControl,
            launchFlags: [
                .cloud: ["--cloud"],
                .remoteControl: ["--remote-control", "--remote-control-session-name-prefix", remoteControlNamePrefix]
            ],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: true,
            modelFlag: "--model",
            effortFlag: "--effort",
            sessionIDFlag: "--session-id"
        ),
        .antigravity: AgentLaunchConfig(
            binary: "agy",
            supportedModes: [.local, .remoteControl],
            cloudFallback: .remoteControl,
            launchFlags: [
                .remoteControl: ["--remote-control"]
            ],
            resumeStyle: .flag("--conversation"),
            appendModeFlagsOnResume: true,
            modelFlag: "--model",
            effortFlag: "--effort"
        ),
        .copilot: AgentLaunchConfig(
            binary: "copilot",
            supportedModes: [.local, .remoteControl],
            cloudFallback: .remoteControl,
            launchFlags: [
                .remoteControl: ["--remote"]
            ],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: true
        ),
        .codex: AgentLaunchConfig(
            binary: "codex",
            supportedModes: [.local, .remoteControl],
            cloudFallback: .remoteControl,
            launchFlags: [:],
            resumeStyle: .subcommand("resume"),
            appendModeFlagsOnResume: false,
            modelFlag: "-m",
            effortFlag: "-c",
            effortValuePrefix: "model_reasoning_effort="
        ),
        .hermes: AgentLaunchConfig(
            binary: "hermes",
            supportedModes: [.local, .remoteControl],
            cloudFallback: .remoteControl,
            launchFlags: [
                .remoteControl: ["--remote"]
            ],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: true
        ),
        .cursor: AgentLaunchConfig(
            binary: "cursor",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .none,
            appendModeFlagsOnResume: false
        ),
        .gemini: AgentLaunchConfig(
            binary: "gemini",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false,
            modelFlag: "--model"
        ),
        .kiro: AgentLaunchConfig(
            binary: "kiro",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        ),
        .grok: AgentLaunchConfig(
            binary: "grok",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        ),
        .pi: AgentLaunchConfig(
            binary: "pi",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        ),
        .openClaw: AgentLaunchConfig(
            binary: "openclaw",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        ),
        .openCode: AgentLaunchConfig(
            binary: "opencode",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        ),
        .aider: AgentLaunchConfig(
            binary: "aider",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .none,
            appendModeFlagsOnResume: false
        ),
        .goose: AgentLaunchConfig(
            binary: "goose",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .subcommand("resume"),
            appendModeFlagsOnResume: false
        ),
        .generic: AgentLaunchConfig(
            binary: "agent",
            supportedModes: [.local],
            cloudFallback: .local,
            launchFlags: [:],
            resumeStyle: .flag("--resume"),
            appendModeFlagsOnResume: false
        )
    ]

    /// Resolved session mode for an agent kind, falling back to supported modes.
    /// E.g. Antigravity, Copilot, and Codex do not have interactive cloud CLI sessions;
    /// their `.cloud` mode falls back to `.remoteControl`.
    public static func resolveMode(kind: AgentKind, mode: AgentSessionMode) -> AgentSessionMode {
        guard let config = configs[kind] else { return .local }
        if config.supportedModes.contains(mode) {
            return mode
        }
        let fallback = (mode == .cloud) ? config.cloudFallback : .local
        FileHandle.standardError.write(Data("Kouen: mode '\(mode.rawValue)' is not supported for \(kind.rawValue); falling back to '\(fallback.rawValue)'\n".utf8))
        return fallback
    }

    /// Flags that go right after the binary when starting a fresh session.
    public static func launchFlags(kind: AgentKind, mode: AgentSessionMode) -> [String] {
        let resolved = resolveMode(kind: kind, mode: mode)
        guard let config = configs[kind] else { return [] }
        return config.launchFlags[resolved] ?? []
    }

    /// Primary CLI executable name for this agent kind.
    public static func binaryName(kind: AgentKind) -> String {
        configs[kind]?.binary ?? kind.rawValue
    }

    public static func supportsModel(kind: AgentKind) -> Bool {
        configs[kind]?.modelFlag != nil
    }

    public static func supportsEffort(kind: AgentKind) -> Bool {
        configs[kind]?.effortFlag != nil
    }

    /// Whether automation jobs for this agent support reusing the previous session (v1: Claude Code only).
    public static func supportsSessionReuse(kind: AgentKind) -> Bool {
        kind == .claudeCode
    }

    /// Whether the agent CLI accepts an explicit session UUID at launch time.
    public static func supportsSessionPinning(kind: AgentKind) -> Bool {
        configs[kind]?.sessionIDFlag != nil
    }

    /// Full shell command string to start a fresh agent session.
    public static func launch(kind: AgentKind, mode: AgentSessionMode, cwd: String? = nil) -> String {
        launch(kind: kind, mode: mode, cwd: cwd, model: nil, effort: nil, pinnedSessionID: nil)
    }

    /// Full shell command string to start a fresh agent session with optional model, effort, and pinned session ID.
    public static func launch(
        kind: AgentKind,
        mode: AgentSessionMode,
        cwd: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        pinnedSessionID: String? = nil
    ) -> String {
        if kind == .cursor {
            return cwd.map { "cursor \($0)" } ?? "cursor ."
        }
        let binary = binaryName(kind: kind)
        var parts = [binary] + launchFlags(kind: kind, mode: mode)
        let config = configs[kind]
        if let sessionIDFlag = config?.sessionIDFlag,
           let pinnedSessionID,
           let uuid = UUID(uuidString: pinnedSessionID) {
            parts.append(sessionIDFlag)
            parts.append(uuid.uuidString.lowercased())
        }
        appendModelAndEffort(to: &parts, config: config, model: model, effort: effort)
        return parts.joined(separator: " ")
    }

    private static func appendModelAndEffort(
        to parts: inout [String],
        config: AgentLaunchConfig?,
        model: String?,
        effort: String?
    ) {
        if let modelFlag = config?.modelFlag, let model, !model.isEmpty {
            parts.append(modelFlag)
            parts.append(shellQuoteIfNeeded(model))
        }
        if let effortFlag = config?.effortFlag, let effort, !effort.isEmpty {
            let prefix = config?.effortValuePrefix ?? ""
            parts.append(effortFlag)
            parts.append(shellQuoteIfNeeded(prefix + effort))
        }
    }

    private static func shellQuoteIfNeeded(_ value: String) -> String {
        let isSafe = value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || scalar == "." || scalar == "_" || scalar == ":" || scalar == "/" || scalar == "=" || scalar == "-"
        }
        if isSafe { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Convenience overload resolving agent from string.
    public static func launch(agent: String, mode: AgentSessionMode, cwd: String? = nil) -> String {
        let kind = kind(from: agent) ?? .claudeCode
        return launch(kind: kind, mode: mode, cwd: cwd)
    }

    public static func resume(kind: AgentKind, sessionID: String, mode: AgentSessionMode = .local) -> String {
        resume(kind: kind, sessionID: sessionID, mode: mode, model: nil, effort: nil)
    }

    /// Full shell command string to resume an existing agent session with optional model and effort flags.
    public static func resume(
        kind: AgentKind,
        sessionID: String,
        mode: AgentSessionMode = .local,
        model: String? = nil,
        effort: String? = nil
    ) -> String {
        var resolved = resolveMode(kind: kind, mode: mode)
        if resolved == .cloud {
            resolved = .remoteControl
        }
        guard let config = configs[kind] else {
            return "agent --resume \(sessionID)"
        }
        let head = config.binary
        var parts: [String]
        switch config.resumeStyle {
        case .subcommand(let sub):
            parts = [head, sub, sessionID]
        case .flag(let flag):
            parts = [head, flag, sessionID]
        case .bare, .none:
            parts = [head, sessionID]
        }
        if config.appendModeFlagsOnResume {
            parts.append(contentsOf: config.launchFlags[resolved] ?? [])
        }
        appendModelAndEffort(to: &parts, config: config, model: model, effort: effort)
        return parts.joined(separator: " ")
    }

    /// Resolves common agent alias strings into an `AgentKind`.
    public static func kind(from string: String) -> AgentKind? {
        let lower = string.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch lower {
        case "claude", "claude-code", "claudecode", "cc":
            return .claudeCode
        case "codex", "cx":
            return .codex
        case "agy", "antigravity", "ag":
            return .antigravity
        case "copilot", "github-copilot", "gh-copilot", "gh":
            return .copilot
        case "kiro", "kiro-cli":
            return .kiro
        case "gemini":
            return .gemini
        case "cursor":
            return .cursor
        case "hermes":
            return .hermes
        case "openclaw", "claw":
            return .openClaw
        case "opencode":
            return .openCode
        case "aider":
            return .aider
        case "goose":
            return .goose
        case "grok":
            return .grok
        case "pi":
            return .pi
        default:
            return AgentKind(rawValue: lower)
        }
    }
}
